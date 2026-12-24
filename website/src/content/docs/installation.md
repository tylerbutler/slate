---
title: Installation
description: How to install slate in your Gleam project.
---

Add slate to your Gleam project:

```bash
gleam add slate
```

This adds slate to your `gleam.toml` dependencies. slate supports Gleam's Erlang target, which runs on the BEAM. It does not support the JavaScript target.

## Requirements

- **Gleam** >= 1.14.0
- **Erlang/OTP** >= 28 (CI covers OTP 28 and 29)
- **Target**: Erlang only

Once you add slate, [continue to Quick start](/quick-start/) to write and read your first table.

## Dependencies

slate needs no database service, and only two Gleam packages. Gleam installs
them for you:

| Package | Purpose |
|---------|---------|
| `gleam_stdlib` | Standard library |
| `gleam_erlang` | Erlang interoperability |

## Exclusive-session native component

Slate loads the native lock library only for exclusive sessions. Hex packages
include the library for [supported platforms](/advanced/exclusive-sessions/#exclusive-session-native-component).

- <a id="source-checkouts"></a>[Build the native library from source](/advanced/exclusive-sessions/#source-checkouts).
- <a id="erlang-shipments-and-escripts"></a>[Deploy the native library with an Erlang shipment or escript](/advanced/exclusive-sessions/#erlang-shipments-and-escripts).

## Upgrading

Upgrade OTP 26 or 27 runtimes to OTP 28 or 29 before adopting the next major
release of slate. This support-policy change does not change the stored data
format.

See the [changelog](https://github.com/tylerbutler/slate/blob/main/CHANGELOG.md) for release history and breaking changes. See [Stability and versioning](/advanced/stability/) for the versioning policy.
