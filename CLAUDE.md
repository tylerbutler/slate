# slate

## Project Overview

Type-safe Gleam wrapper for Erlang DETS (Disk Erlang Term Storage). Provides persistent key-value storage backed by files on disk, targeting the Erlang (BEAM) runtime.

## Build Commands

```bash
gleam build              # Compile project
gleam test               # Run tests
gleam check              # Type check without building
gleam format src test    # Format code
gleam docs build         # Generate documentation
```

## Just Commands

```bash
just deps         # Download dependencies
just build        # Build project and generate Gleam/Rust SBOMs
just sbom         # Generate separate CycloneDX JSON inventories
just sbom-check   # Check generated inventories against the lockfiles
just sbom-package-check <archive> # Compare packaged SBOMs with qualified bytes
just test         # Run tests
just format       # Format code
just format-check # Check formatting
just check        # Type check
just docs         # Build documentation
just ci           # Run all CI checks (doctor, format, check, test, build)
just pr           # Alias for ci (use before PR)
just main         # Extended checks for main branch
just clean        # Remove build artifacts
just doctor       # Check Trellis workspace and changelog invariants
just changelog-preview # Preview the next version
just release-pr   # Request coordinated release preparation on main
just release-recover <pr> # Recover publication at the original release merge
just release-check # Check release coordination without remote writes
```

Keep `just` for top-level coordination; its package recipes call Trellis.
Configure Trellis in `[tools.trellis]` in the root `gleam.toml`. Register
`slate` and `examples/dotes` as members so Trellis updates the example's lockfile.
Exclude the example only from releases; include it in normal workspace tasks.

## Project Structure

```
src/
├── slate.gleam                # Shared types (DetsError, AccessMode, RepairPolicy, TableInfo)
├── slate_dets_ffi.erl        # Erlang FFI for DETS operations
├── slate_dets_lifetime.erl   # Path reservations through DETS process shutdown
├── slate_with_table_ffi.erl  # Close-on-exit helper used by with_table
└── slate/
    ├── set.gleam             # Set tables (unique keys)
    ├── bag.gleam             # Bag tables (multiple distinct values per key)
    └── duplicate_bag.gleam   # Duplicate bag tables (duplicates allowed)
test/
├── slate_test.gleam            # Test entry point (unitest.main)
├── test_helper.gleam           # Shared test utilities (cleanup, unique paths)
├── set_test.gleam              # Set table tests
├── bag_test.gleam              # Bag table tests
├── duplicate_bag_test.gleam    # Duplicate bag table tests
├── set_otp_test.gleam          # Set OTP integration tests
├── bag_otp_test.gleam          # Bag OTP integration tests
├── duplicate_bag_otp_test.gleam # Duplicate bag OTP integration tests
├── access_mode_test.gleam      # Read-only access mode tests
├── delete_object_test.gleam    # delete_object tests across table types
├── error_handling_test.gleam   # Error handling and type mismatch tests
├── update_counter_test.gleam   # Atomic counter tests
├── corruption_test.gleam       # Corruption detection and repair tests
├── is_dets_file_test.gleam     # File validation tests
└── test_helper_test.gleam      # Tests for test helpers
```

## Architecture

### Module Organization

- **`slate`**: Shared types — `DetsError`, `AccessMode`, `RepairPolicy`, `TableInfo`
- **`slate/set`**: Set tables — one value per key, `insert` overwrites
- **`slate/bag`**: Bag tables — multiple distinct values per key
- **`slate/duplicate_bag`**: Duplicate bag tables — allows duplicate key-value pairs
- **`slate_dets_ffi.erl`**: Erlang FFI wrapping `dets:*` calls with try-catch error translation
- **`slate_dets_lifetime.erl`**: Private VM-wide path/name reservation service. Keep reservations through actual DETS shutdown, including caller death. Service failure blocks new opens until VM restart; do not restart it with empty state.
- **`slate_with_table_ffi.erl`**: Erlang helper that closes tables when `with_table` callbacks return or raise

### FFI Pattern

Gleam `RepairPolicy` constructors map directly to Erlang atoms:
- `AutoRepair` → `auto_repair` → `{repair, true}`
- `ForceRepair` → `force_repair` → `{repair, force}`
- `NoRepair` → `no_repair` → `{repair, false}`

DETS error atoms map back to Gleam `DetsError` constructors:
- `not_found` → `NotFound`
- `key_already_present` → `KeyAlreadyPresent`
- `{file_error, path, enoent}` → `FileNotFound(context)`
- `{file_error, path, eacces}` / `{file_error, path, {error, eacces}}` / `{file_error, path, {error, einval}}` / `{access_mode, path}` → `AccessDenied(context)`
- `{type_mismatch, path}` / `{keypos_mismatch, path}` → `TypeMismatch(context)`
- `{incompatible_arguments, path}` / `incompatible_arguments` → `AlreadyOpen(context)` (open supplies its known path when OTP omits it)
- `{file_error, path, efbig}` / `{no_more_space_on_file, path}` → `FileSizeLimitExceeded(context)`
- `badarg` / `{no_such_table, _}` → `TableDoesNotExist`
- `{not_a_dets_file, path}` → `NotADetsFile(context)`
- `{needs_repair, path}` → `NeedsRepair(context)`
- `DecodeErrors(List(decode.DecodeError))` — returned by read operations when data on disk doesn't match the provided decoders
- Any other error → `UnexpectedError(formatted_string)`

`FileErrorContext(path: Option(String), reason: String)` keeps OTP filenames and
diagnostic reasons, including nested file-error reasons. Pathless errors use
`None`; rename failures retain both filenames in `reason` rather than choosing
one. `error_code` and `error_message` omit this context. Constructor payloads are
a breaking change; see `docs/file-error-context-migration.md`.

### Key Design Decisions

- **Module name**: `slate` (not `dets`) to avoid Erlang module name collision
- **Opaque table handles**: `Set(k, v)`, `Bag(k, v)`, `DuplicateBag(k, v)` enforce type safety
- **Bounded table-name pool**: `slate_dets_ffi.erl` reuses a fixed internal pool of DETS table names instead of creating one atom per path
- **`with_table` helper**: Requires explicit repair and access options. Closes when the callback returns and attempts cleanup if the callback raises, but cannot close the table if the owning process is killed outright

## Dependencies

### Runtime
- `gleam_stdlib` - Standard library
- `gleam_erlang` - Erlang interop

### Development
- `unitest` - Testing framework

## Testing

```bash
just test
# or
gleam test
```

Tests create temporary `.dets` files and clean them up after each test.
Use `assert` for boolean checks and `let assert` for pattern matches.
Run one file with `gleam test -- test/set_test.gleam`
or one test with `gleam test -- --test set_test.set_insert_lookup_test`.
Use `gleam test -- --seed 123` to repeat the same random order.
Keep the default sequential execution; tests change VM-wide state, so do not
use `--workers`.

## Tool Versions

Managed via mise with `.mise.toml` as the source of truth for local setup and CI:
- Erlang 29.1.2 (OTP 28 minimum; CI covers OTP 28 and 29)
- Gleam 1.19.1
- just 1.38.0
- Node.js 22
- Rebar3 3.27.0 (for the dotes example's Erlang dependencies)
- Trellis: `github:tylerbutler/trellis` in `.mise.toml`
- licence_audit 1.0.0-rc.2 native tool and Syft 1.57.0 for SBOMs, not runtime dependencies

The shared `.github/actions/setup-mise` action installs and caches tools.
Do not add a root `.tool-versions` file; Cloudflare Workers Builds detects it
and can fail before the website build starts.

## CI/CD

### Workflows
- **ci.yml**: Trellis doctor, format check, type check, build, test, docs
- **pr.yml**: PR title validation (commitlint), Trellis changelog check and preview
- **release.yml**: Queued native Trellis preparation, exact-merge qualification,
  Hex publication, then tags/GitHub Release and SBOM assets, with revision-bound recovery
  - Trellis titles use `release: slate v<version>`; commitlint accepts `release`.
  - Resume pending intent, skip unchanged content, and continue candidate labels.
    Promote explicitly with `pre=none`; recover incomplete releases by PR number.
  - Workflow job conditions route preparation and publication; `needs` orders jobs.
    Keep `release.cjs` limited to cross-run policy and original SBOM evidence.
  - Preserve five-target native artifacts and consumer proofs. Tag pushes do not
    trigger publication. Do not change secrets/settings or bypass revision checks.
  - Preserve the original `slate-sbom` artifact ID and ZIP digest in
    `trellis/sbom-qualification`. Missing or expired evidence blocks recovery.
    Use Trellis 1.8's package-scoped required assets and draft finalization;
    never replace conflicting assets. Include both documents under `priv/sbom`
    in Hex packages. Restore canonical bytes before export, compare any existing
    Hex package before proceeding, and verify published bytes before tagging.
    Restore native inputs from the qualified archive only after verifying its
    signed source-checkout revision; keep all platform/package proofs in CI.
    Signatures use detached GitHub attestations, not embedded JSON signatures.

### Changelog

Run `just change <kind> "<body>"` to create a Trellis TOML fragment in
`.changes/unreleased/` for user-facing changes. Omit entries for contributor-only
tooling, CI, and internal documentation changes. Missing-entry reminders are
advisory; invalid fragments fail CI. Keep the existing kind-to-version rules in
`gleam.toml`: Breaking is major, Added is minor, and the other kinds are patch.
Trellis generates `CHANGELOG.md` from `.changes/slate/v<version>.md`; do not
edit the generated file to add entries.

## Conventions

- Use Result types over exceptions
- Exhaustive pattern matching
- Follow `gleam format` output
- Keep public API minimal
- Document public functions with `///` comments

## Commit Messages

Use [Conventional Commits](https://www.conventionalcommits.org/):

```
feat(set): add batch insert support
fix(bag): handle concurrent access correctly
docs: update installation instructions
```

Types: `feat`, `fix`, `docs`, `style`, `refactor`, `perf`, `test`, `build`, `ci`, `chore`

## DETS Limitations

- **2 GB maximum file size** per table
- **No `ordered_set`** table type (unlike ETS)
- **Disk I/O** on every operation — not suitable for high-frequency reads
- **Tables must be closed properly** — `with_table` closes on callback return and attempts cleanup on callback failure, but abrupt process exits can still leave DETS needing repair
- **Bounded table-name pool** — slate avoids unbounded atom growth, but only a bounded number of distinct tables can be open at once

## Design Context

The `website/` docs site (Astro Starlight, deployed to slate.tylerbutler.com) has captured design context:

- **PRODUCT.md** (repo root) — strategic context: product register, docs-first, broader-BEAM-developer audience, "gap-filler" positioning, anti-references, WCAG AA baseline.
- **DESIGN.md** (repo root) — visual system: the "Slate Ledger" blue-gray tonal palette, Schibsted Grotesk + Spline Sans Mono typography, flat/tonal elevation, named rules.

Read both before doing any design or content work on `website/`.
