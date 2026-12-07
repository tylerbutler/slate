// Executed in disposable BEAM VMs so injection/quarantine cannot affect other
// tests. Calls go through the public Gleam Store API, never forged handles.
import dotes/store
import gleam/erlang/process
import gleam/list
import gleam/option.{None}
import gleam/string
import simplifile
import slate
import slate/exclusive
import store_test_helper as helper

pub fn run(fault: helper.Fault, path: String) -> Nil {
  case fault {
    // The CLI case patches only argv.load and store.open in its private VM.
    helper.CliCommands -> Nil
    _ -> helper.install(fault)
  }
  case fault {
    helper.CleanupFailures -> cleanup_failures(path)
    helper.NestedStartupFailure -> nested_startup_failure(path)
    helper.RetryTags | helper.RetryHistory -> retry_delete(path, fault)
    helper.SerialUpdates -> serial_mutations(path, False)
    helper.UpdateThenDelete -> serial_mutations(path, True)
    helper.OwnerDiesDuringRequest -> owner_dies_during_request(path)
    helper.OwnerDiesDuringClose -> owner_dies_during_close(path)
    helper.OwnerDiesDuringStartup -> owner_dies_during_startup(path)
    helper.NativeUnavailable -> native_unavailable(path)
    helper.ParentDiesDuringCleanup -> parent_dies_during_cleanup(path)
    helper.WebBusy
    | helper.TuiStartupExit
    | helper.WebRuntimeExit
    | helper.TuiRuntimeExit -> helper.exercise_entrypoint(fault, path)
    helper.CliCommands -> helper.exercise_entrypoint(fault, path)
  }
  helper.assert_no_protocol_leaks()
}

pub fn cli_commands(path: String) -> Nil {
  let usage = helper.cli_command([])
  assert string.contains(usage, "dotes create \"Title\" \"Body\"")
  assert string.contains(usage, "dotes save <id>")
  let empty = helper.cli_command(["show"])
  assert string.contains(empty, "No notes yet.")
  assert string.contains(empty, "dotes create \"Title\" \"Body\"")

  assert helper.cli_command(["create", "original title", "first body"])
    == "✓ Created note #1\n"
  let assert Ok(client) = store.open_in(path)
  let assert Ok(note) = store.get_note(client, 1)
  assert note.title == "original title"
  assert note.body == "first body"
  // Give the original nonempty history and tags so accidental edits or resets
  // cannot pass a comparison of empty supplementary sections.
  let assert Ok(Nil) = store.update_note(client, 1, "original body")
  let assert Ok(True) = store.toggle_tag(client, 1, "keep")
  let assert Ok(original) = store.get_detail(client, 1)
  let assert Ok([first_revision]) = original.history
  assert first_revision.body == "first body"
  assert original.tags == Ok(["keep"])
  let assert Ok(Nil) = store.close(client)

  assert helper.cli_command(["create", "1", "numeric title body"])
    == "✓ Created note #2\n"
  let assert Ok(client) = store.open_in(path)
  assert store.get_detail(client, 1) == Ok(original)
  let assert Ok(numeric) = store.get_detail(client, 2)
  assert numeric.note.title == "1"
  assert numeric.note.body == "numeric title body"
  assert numeric.tags == Ok([])
  assert numeric.history == Ok([])
  let assert Ok(Nil) = store.close(client)

  assert helper.cli_command(["save", "1", "legacy updated body"])
    == "✓ Updated note #1\n"
  let assert Ok(client) = store.open_in(path)
  let assert Ok(updated) = store.get_detail(client, 1)
  assert updated.note
    == store.Note(..original.note, body: "legacy updated body")
  assert updated.tags == original.tags
  let assert Ok(history) = updated.history
  assert list.length(history) == 2
  assert list.contains(history, first_revision)
  assert list.map(history, fn(revision) { revision.body })
    |> list.sort(string.compare)
    == ["first body", "original body"]
  assert store.get_detail(client, 2) == Ok(numeric)
  let assert Ok(Nil) = store.close(client)

  assert helper.cli_command(["save", "legacy title", "legacy created body"])
    == "✓ Created note #3\n"
  let assert Ok(client) = store.open_in(path)
  assert store.get_detail(client, 1) == Ok(updated)
  assert store.get_detail(client, 2) == Ok(numeric)
  let assert Ok(legacy) = store.get_detail(client, 3)
  assert legacy.note.title == "legacy title"
  assert legacy.note.body == "legacy created body"
  assert legacy.tags == Ok([])
  assert legacy.history == Ok([])
  let assert Ok(notes) = store.list_notes(client)
  assert list.length(notes.notes) == 3
  let assert Ok(Nil) = store.close(client)
  Nil
}

fn seeded(path: String) -> store.Store {
  let assert Ok(client) = store.open_in(path)
  let assert Ok(1) = store.create_note(client, "title", "original")
  client
}

fn cleanup_failures(path: String) -> Nil {
  let client = seeded(path)
  let assert Error(store.Sessions(issues)) = store.close(client)
  assert list.map(issues, fn(issue) { issue.table })
    == [store.History, store.Tags]
  list.each(issues, fn(issue) {
    let assert exclusive.CleanupFailed(None, [exclusive.CloseFailure(_)]) =
      issue.error
    Nil
  })
  // The first close failure did not skip any of the other three sessions.
  assert helper.close_attempts()
    == ["history.dets", "tags.dets", "notes.dets", "counter.dets"]
  // Counter and notes really released; tags still fail closed. Never manually
  // close or remove quarantined resources: only this disposable VM's exit can.
  let assert Error(store.Sessions([
    store.SessionIssue(store.Tags, exclusive.AcquisitionFailed(exclusive.Busy)),
  ])) = store.open_in(path)
  assert helper.close_attempts() == ["notes.dets", "counter.dets"]
}

fn nested_startup_failure(path: String) -> Nil {
  let assert Ok(Nil) = simplifile.create_directory_all(path)
  let assert Ok(Nil) = simplifile.write(path <> "/notes.dets", "not DETS")
  let assert Error(
    store.Sessions([
      store.SessionIssue(
        store.Notes,
        exclusive.SessionFailed(exclusive.OpenFailure(slate.NotADetsFile(_))),
      ),
      store.SessionIssue(
        store.Counter,
        exclusive.CleanupFailed(None, [exclusive.CloseFailure(_)]),
      ),
    ]) as error,
  ) = store.open_in(path)
  let message = store.error_message(error)
  assert string.contains(message, "notes:")
  assert string.contains(message, "counter:")
  assert string.contains(message, "cleanup failed")
  assert !string.contains(message, "private-injected-diagnostic")
  assert helper.close_attempts() == ["counter.dets"]
  let assert Error(store.Sessions([
    store.SessionIssue(
      store.Counter,
      exclusive.AcquisitionFailed(exclusive.Busy),
    ),
  ])) = store.open_in(path)
  Nil
}

fn retry_delete(path: String, fault: helper.Fault) -> Nil {
  let client = seeded(path)
  let assert Ok(True) = store.toggle_tag(client, 1, "tag")
  let assert Ok(Nil) = store.update_note(client, 1, "updated")
  let assert Error(store.Storage(slate.AccessDenied(_))) =
    store.delete_note(client, 1)
  let assert Ok(note) = store.get_note(client, 1)
  assert note.body == "updated"
  let assert Ok([_]) = store.get_history(client, 1)
  assert store.get_tags(client, 1)
    == case fault {
      helper.RetryTags -> Ok(["tag"])
      _ -> Ok([])
    }
  let assert Ok(Nil) = store.delete_note(client, 1)
  assert store.get_note(client, 1) == Error(store.Storage(slate.NotFound))
  assert store.get_tags(client, 1) == Ok([])
  assert store.get_history(client, 1) == Ok([])
  assert store.delete_note(client, 1) == Error(store.Storage(slate.NotFound))
  let assert Ok(Nil) = store.close(client)
  Nil
}

fn serial_mutations(path: String, delete: Bool) -> Nil {
  let client = seeded(path)
  let first = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(first, store.update_note(client, 1, "A"))
  })
  // Pause precisely between reading the original and archiving it.
  let owner = helper.checkpoint()
  let second = process.new_subject()
  process.spawn_unlinked(fn() {
    let result = case delete {
      True -> store.delete_note(client, 1)
      False -> store.update_note(client, 1, "B")
    }
    process.send(second, result)
  })
  helper.await_queued(owner)
  assert process.receive(second, 0) == Error(Nil)
  helper.resume(owner)
  let assert Ok(Ok(Nil)) = process.receive(first, 5000)
  let assert Ok(Ok(Nil)) = process.receive(second, 5000)
  case delete {
    True -> {
      assert store.get_note(client, 1) == Error(store.Storage(slate.NotFound))
      assert store.get_history(client, 1) == Ok([])
      assert store.get_tags(client, 1) == Ok([])
      assert store.update_note(client, 1, "cannot resurrect")
        == Error(store.Storage(slate.NotFound))
    }
    False -> {
      let assert Ok(note) = store.get_note(client, 1)
      assert note.body == "B"
      let assert Ok(history) = store.get_history(client, 1)
      assert list.map(history, fn(r) { r.body }) |> list.sort(string.compare)
        == ["A", "original"]
    }
  }
  let assert Ok(Nil) = store.close(client)
  Nil
}

fn owner_dies_during_request(path: String) -> Nil {
  let client = seeded(path)
  let reply = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(reply, store.update_note(client, 1, "unknown"))
  })
  process.kill(helper.checkpoint())
  let assert Ok(Error(store.OwnerStopped(_))) = process.receive(reply, 5000)
  assert_dead(client)
  let next = helper.reacquire(path, 5000)
  let assert Ok(Nil) = store.close(next)
  Nil
}

fn owner_dies_during_close(path: String) -> Nil {
  let client = seeded(path)
  let assert Ok(Nil) = store.update_note(client, 1, "updated")
  let owner = helper.last_writer()
  let reply = process.new_subject()
  process.spawn_unlinked(fn() { process.send(reply, store.close(client)) })
  let guardian = helper.checkpoint()
  // Close has started, but acknowledgement must not precede cleanup.
  assert process.receive(reply, 0) == Error(Nil)
  process.kill(owner)
  let assert Ok(Error(store.OwnerStopped(_))) = process.receive(reply, 5000)
  helper.resume(guardian)
  assert_dead(client)
  let next = helper.reacquire(path, 5000)
  let assert Ok(Nil) = store.close(next)
  Nil
}

fn owner_dies_during_startup(path: String) -> Nil {
  let reply = process.new_subject()
  // This opener must remain alive after sending its result; otherwise it would
  // itself trigger parent-lifetime cleanup and obscure the owner-death check.
  let done = process.new_subject()
  process.spawn_unlinked(fn() {
    let stop = process.new_subject()
    process.send(done, stop)
    process.send(reply, store.open_in(path))
    process.receive_forever(stop)
  })
  let guardian = helper.checkpoint()
  process.kill(helper.opening_owner(guardian))
  let assert Ok(Error(store.OwnerStopped(_))) = process.receive(reply, 5000)
  helper.resume(guardian)
  let assert Ok(stop) = process.receive(done, 5000)
  process.send(stop, Nil)
  let next = helper.reacquire(path, 5000)
  let assert Ok(Nil) = store.close(next)
  Nil
}

fn native_unavailable(path: String) -> Nil {
  let assert Error(store.Sessions([
    store.SessionIssue(
      store.Counter,
      exclusive.AcquisitionFailed(exclusive.NativeUnavailable(_)),
    ),
  ])) = store.open_in(path)
  assert simplifile.is_file(path <> "/counter.dets") == Ok(False)
  Nil
}

fn assert_dead(client: store.Store) -> Nil {
  let assert Error(store.OwnerStopped(_)) = store.get_note(client, 1)
  let assert Error(store.OwnerStopped(_)) = store.close(client)
  Nil
}

fn parent_dies_during_cleanup(path: String) -> Nil {
  let output =
    helper.capture_error(fn() {
      let ready = process.new_subject()
      let parent =
        process.spawn_unlinked(fn() {
          let close = process.new_subject()
          let client = seeded(path)
          let assert Ok(Nil) = store.update_note(client, 1, "updated")
          process.send(ready, close)
          process.receive_forever(close)
          store.close(client)
        })
      let assert Ok(close) = process.receive(ready, 5000)
      let owner = helper.last_writer()
      let monitor = process.monitor(owner)
      process.send(close, Nil)
      let guardian = helper.checkpoint()
      let parent_monitor = process.monitor(parent)
      process.kill(parent)
      let assert Ok(_) =
        process.new_selector()
        |> process.select_specific_monitor(parent_monitor, fn(down) { down })
        |> process.selector_receive(5000)
      process.demonitor_process(parent_monitor)
      helper.resume(guardian)
      let assert Ok(_) =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(down) { down })
        |> process.selector_receive(5000)
      process.demonitor_process(monitor)
      assert helper.close_attempts()
        == ["history.dets", "tags.dets", "notes.dets", "counter.dets"]
      // Failed tags remain quarantined, although counter and notes cleaned up.
      let assert Error(store.Sessions([
        store.SessionIssue(
          store.Tags,
          exclusive.AcquisitionFailed(exclusive.Busy),
        ),
      ])) = store.open_in(path)
      Nil
    })
  assert string.contains(output, "tags:")
  assert string.contains(output, "cleanup failed")
  assert !string.contains(output, "private-injected-diagnostic")
}
