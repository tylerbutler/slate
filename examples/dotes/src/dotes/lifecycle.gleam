//// Linked UI children belong to a private lifecycle process. This lets us
//// trap before startup without changing the calling process's trap flag or
//// consuming any of its unrelated exit messages.

import dotes/store
import gleam/erlang/process
import gleam/io
import gleam/option.{type Option, None, Some}

type Event {
  ChildStopped(process.ExitReason)
  ParentStopped
  LinkedExit(process.ExitMessage)
}

type Shutdown {
  Shutdown
}

// Gleam has no try/after or typed API to enumerate a process's direct links.
// Keep exception handling and link inspection in this private Erlang boundary.
@external(erlang, "dotes_lifecycle_ffi", "with_cleanup")
fn with_cleanup(run: fn() -> Nil, cleanup: fn() -> Nil) -> Nil

@external(erlang, "dotes_lifecycle_ffi", "stop_owned_links")
fn stop_owned_links() -> Nil

// gleam_erlang has no atomic monitored spawn. Keep proc_lib crash reports and
// the actual exit reason even when startup fails before the caller can run.
@external(erlang, "dotes_lifecycle_ffi", "spawn_monitored")
fn spawn_monitored(run: fn() -> Nil) -> #(process.Pid, process.Monitor)

// Keep one private tail Pid in the owner's process dictionary. The dependency
// has no typed process-local storage API. Spawn and tail replacement happen
// synchronously in the owner; callback execution never blocks the owner.
@external(erlang, "dotes_lifecycle_ffi", "spawn_ordered")
fn spawn_ordered(run: fn(Option(process.Pid)) -> Nil) -> Nil

/// Run a blocking effect outside its component's message loop.
/// Callbacks from one owner run in submission order, including store writes.
/// Failure propagates through a normal process link. A private guardian also
/// stops the worker when the component exits normally. No caller flags change.
pub fn spawn_worker(callback: fn() -> Nil) -> Nil {
  let owner = process.self()
  spawn_ordered(fn(previous) {
    let worker = process.self()
    let ready = process.new_subject()
    let _ =
      process.spawn(fn() {
        let owner_monitor = process.monitor(owner)
        let worker_monitor = process.monitor(worker)
        process.send(ready, Nil)
        process.new_selector()
        |> process.select_specific_monitor(owner_monitor, fn(_) {
          // A normal linked exit does not stop a process blocked in store.await.
          // kill also works if a callback has started trapping exits.
          process.kill(worker)
        })
        |> process.select_specific_monitor(worker_monitor, fn(_) { Nil })
        |> process.selector_receive_forever
      })
    process.receive_forever(ready)
    case previous {
      None -> Nil
      Some(pid) -> {
        let monitor = process.monitor(pid)
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(_) { Nil })
        |> process.selector_receive_forever
        process.demonitor_process(monitor)
      }
    }
    case process.is_alive(owner) {
      True -> callback()
      False -> Nil
    }
  })
}

/// Run one linked application with a store. Startup must return its main child
/// Pid or a safe display message. Return only after store cleanup has completed.
/// The caller's exit-trapping state is unchanged.
pub fn run(
  directory: String,
  start: fn(store.Store) -> Result(process.Pid, String),
) -> Nil {
  let parent = process.self()
  let #(_worker, monitor) =
    spawn_monitored(fn() {
      // Before invoking any API which can create linked children, including
      // children that fail before startup returns their Pid.
      process.trap_exits(True)
      let parent_monitor = process.monitor(parent)
      use <- with_cleanup(_, stop_owned_links)
      case store.open_in(directory) {
        Error(error) ->
          io.println("Error opening store: " <> store.error_message(error))
        Ok(client) -> {
          // Keep this process alive and trapping until close replies, including
          // when startup panics. The unlinked store owner monitors this process.
          use <-
            with_cleanup(_, fn() {
              case store.close(client) {
                Ok(Nil) -> Nil
                Error(error) ->
                  io.println(
                    "Error closing store: " <> store.error_message(error),
                  )
              }
            })
          case start(client) {
            Error(message) -> io.println(message)
            Ok(child) -> wait(child, parent_monitor)
          }
        }
      }
      process.demonitor_process(parent_monitor)
    })
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(down) {
    case down.reason {
      process.Normal -> Nil
      _ -> io.println("The dotes application lifecycle stopped unexpectedly.")
    }
  })
  |> process.selector_receive_forever
  process.demonitor_process(monitor)
}

fn wait(child: process.Pid, parent_monitor: process.Monitor) -> Nil {
  let monitor = process.monitor(child)
  let selector =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) {
      ChildStopped(down.reason)
    })
    |> process.select_specific_monitor(parent_monitor, fn(_) { ParentStopped })
    |> process.select_trapped_exits(LinkedExit)
  wait_loop(child, selector)
  process.demonitor_process(monitor)
}

fn wait_loop(child: process.Pid, selector: process.Selector(Event)) -> Nil {
  case process.selector_receive_forever(selector) {
    ChildStopped(process.Normal) -> Nil
    ChildStopped(_) -> io.println("The dotes application stopped unexpectedly.")
    ParentStopped -> {
      process.send_abnormal_exit(child, Shutdown)
      wait_loop(child, selector)
    }
    LinkedExit(exit) -> {
      // All links in this private worker were created by its startup callback,
      // never by its caller. The main child's exact monitor is authoritative.
      case exit.pid == child, exit.reason {
        True, _ | False, process.Normal -> Nil
        False, _ -> {
          io.println("A dotes application child stopped unexpectedly.")
          process.send_abnormal_exit(child, Shutdown)
        }
      }
      wait_loop(child, selector)
    }
  }
}
