import dotes/lifecycle
import dotes/store
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import simplifile
import slate
import slate/duplicate_bag
import slate/exclusive
import slate/set
import store_test_helper as helper

pub fn list_summaries_project_during_fold_and_sort_in_caller_test() {
  use client, _path <- helper.with_store
  assert store.list_note_summaries(client) == Ok(store.NoteListing([], []))
  let body = string.repeat("full note body\n", 1024)
  let expected =
    list.repeat(Nil, 32)
    |> list.map(fn(_) {
      let assert Ok(id) = store.create_note(client, "title", body)
      let assert Ok(note) = store.get_note(client, id)
      #(id, store.NoteSummary(note.title, note.created_at))
    })
  let assert Ok(listing) =
    helper.assert_caller_sort(fn() { store.list_note_summaries(client) })
  assert listing.notes == expected
  assert listing.decode_errors == []
  assert store.listing_warning(listing) == None
  let assert Ok(full) =
    helper.assert_caller_sort(fn() { store.list_notes(client) })
  assert list.map(full.notes, fn(pair) { pair.0 })
    == list.map(expected, fn(pair) { pair.0 })
  list.each(full.notes, fn(pair) {
    let #(id, note) = pair
    assert note.body == body
    let assert Ok(detail) = store.get_detail(client, id)
    assert detail.note == note
  })
}

pub fn list_summaries_preserve_malformed_record_diagnostics_test() {
  use client, _path <- helper.with_malformed_note
  let assert Ok(3) = store.create_note(client, "third", "third body")
  let assert Ok(full) = store.list_notes(client)
  let assert Ok(listing) = store.list_note_summaries(client)
  assert listing.notes
    == list.map(full.notes, fn(pair) {
      let #(id, note) = pair
      #(id, store.NoteSummary(note.title, note.created_at))
    })
  assert list.map(listing.notes, fn(pair) { pair.0 }) == [1, 3]
  let assert [[_, ..]] = listing.decode_errors
  assert listing.decode_errors == full.decode_errors
  assert store.listing_warning(listing) == store.listing_warning(full)
  let assert Ok(Nil) = store.delete_note(client, 1)
  let assert Ok(Nil) = store.delete_note(client, 3)
  let assert Ok(store.NoteListing([], errors)) =
    store.list_note_summaries(client)
  assert errors == full.decode_errors
  let assert Ok(Nil) = store.delete_note(client, 2)
  assert store.list_note_summaries(client) == Ok(store.NoteListing([], []))
}

pub fn list_notes_keeps_readable_records_and_reports_each_failure_test() {
  use client, _path <- helper.with_malformed_note
  let assert Ok(3) = store.create_note(client, "third", "body")
  let assert Ok(listing) = store.list_notes(client)
  assert list.map(listing.notes, fn(pair) { pair.0 }) == [1, 3]
  let assert [#(1, note), _] = listing.notes
  assert note.title == "readable title"
  assert note.body == "readable body"
  let assert [[_, ..]] = listing.decode_errors
  let assert Some(warning) = store.listing_warning(listing)
  assert string.contains(warning, "Malformed note records: 1.")
  assert !string.contains(warning, "private malformed note")
  let assert Ok(Nil) = store.delete_note(client, 1)
  let assert Ok(Nil) = store.delete_note(client, 3)
  let assert Ok(store.NoteListing([], [[_, ..]])) = store.list_notes(client)
  Nil
}

pub fn delete_malformed_note_removes_undecodable_dependents_test() {
  use client, _path <- helper.with_malformed_note
  let assert Error(store.Storage(slate.DecodeErrors(_))) =
    store.get_note(client, 2)
  let assert Error(store.Storage(slate.DecodeErrors(_))) =
    store.get_tags(client, 2)
  let assert Error(store.Storage(slate.DecodeErrors(_))) =
    store.get_history(client, 2)
  let assert Ok(Nil) = store.delete_note(client, 2)
  assert store.get_note(client, 2) == Error(store.Storage(slate.NotFound))
  assert store.get_tags(client, 2) == Ok([])
  assert store.get_history(client, 2) == Ok([])
  assert store.delete_note(client, 2) == Error(store.Storage(slate.NotFound))
  let assert Ok(listing) = store.list_notes(client)
  let assert [#(1, _)] = listing.notes
  assert listing.decode_errors == []
  assert store.listing_warning(listing) == None
}

pub fn record_decoders_accept_legitimate_records_test() {
  use client, _path <- helper.with_store
  let assert Ok(1) = store.create_note(client, "title", "original")
  let assert Ok(original) = store.get_note(client, 1)
  assert original.title == "title"
  assert original.body == "original"
  let assert Ok(Nil) = store.update_note(client, 1, "edited")
  let assert Ok(edited) = store.get_note(client, 1)
  assert edited == store.Note("title", "edited", original.created_at)
  let assert Ok([revision]) = store.get_history(client, 1)
  assert revision.body == "original"
  assert revision.edited_at >= original.created_at
}

pub fn note_decoder_rejects_wrong_tag_and_arity_test() {
  let fields = [dynamic.string("title"), dynamic.string("body"), dynamic.int(1)]
  let tag = atom.to_dynamic(atom.create("note"))
  let wrong_tag = atom.to_dynamic(atom.create("other"))
  let malformed = [
    dynamic.array([wrong_tag, ..fields]),
    dynamic.array([dynamic.string("note"), ..fields]),
    dynamic.array([tag, ..list.take(fields, 2)]),
    dynamic.array([tag, ..list.append(fields, [dynamic.int(2)])]),
    dynamic.list([tag, ..fields]),
    dynamic.properties([
      #(dynamic.int(0), tag),
      #(dynamic.int(1), dynamic.string("title")),
      #(dynamic.int(2), dynamic.string("body")),
      #(dynamic.int(3), dynamic.int(1)),
    ]),
  ]
  use client <- with_stored_records(malformed, [])
  let assert Ok(listing) = store.list_notes(client)
  assert listing.notes == []
  assert list.length(listing.decode_errors) == list.length(malformed)
  list.index_fold(malformed, Nil, fn(_, _, index) {
    let assert Error(store.Storage(slate.DecodeErrors([_, ..]))) =
      store.get_note(client, index + 1)
    Nil
  })
}

pub fn revision_decoder_rejects_wrong_tag_and_arity_test() {
  let fields = [dynamic.string("body"), dynamic.int(1)]
  let tag = atom.to_dynamic(atom.create("revision"))
  let wrong_tag = atom.to_dynamic(atom.create("other"))
  let malformed = [
    dynamic.array([wrong_tag, ..fields]),
    dynamic.array([dynamic.string("revision"), ..fields]),
    dynamic.array([tag, ..list.take(fields, 1)]),
    dynamic.array([tag, ..list.append(fields, [dynamic.int(2)])]),
    dynamic.list([tag, ..fields]),
    dynamic.properties([
      #(dynamic.int(0), tag),
      #(dynamic.int(1), dynamic.string("body")),
      #(dynamic.int(2), dynamic.int(1)),
    ]),
  ]
  use client <- with_stored_records([], malformed)
  list.index_fold(malformed, Nil, fn(_, _, index) {
    let assert Error(store.Storage(slate.DecodeErrors([_, ..]))) =
      store.get_history(client, index + 1)
    Nil
  })
}

fn with_stored_records(
  notes: List(dynamic.Dynamic),
  revisions: List(dynamic.Dynamic),
  run: fn(store.Store) -> Nil,
) -> Nil {
  let path = helper.directory()
  let assert Ok(Nil) = simplifile.create_directory_all(path)
  let assert Ok(notes_table) =
    set.open(path <> "/notes.dets", decode.int, decode.dynamic)
  list.index_fold(notes, Nil, fn(_, value, index) {
    let assert Ok(Nil) = set.insert(notes_table, index + 1, value)
    Nil
  })
  let assert Ok(Nil) = set.close(notes_table)
  let assert Ok(history_table) =
    duplicate_bag.open(path <> "/history.dets", decode.int, decode.dynamic)
  list.index_fold(revisions, Nil, fn(_, value, index) {
    let assert Ok(Nil) = duplicate_bag.insert(history_table, index + 1, value)
    Nil
  })
  let assert Ok(Nil) = duplicate_bag.close(history_table)
  let assert Ok(client) = store.open_in(path)
  run(client)
  let assert Ok(Nil) = store.close(client)
  helper.assert_no_protocol_leaks()
  let assert Ok(Nil) = simplifile.delete(path)
  Nil
}

pub fn contention_and_reacquisition_test() {
  helper.contention(helper.directory())
}

pub fn busy_and_persistence_test() {
  let path = helper.directory()
  let assert Ok(client) = store.open_in(path)
  let assert Ok(1) = store.create_note(client, "title", "body")
  let assert Error(error) = store.open_in(path)
  assert error
    == store.Sessions([
      store.SessionIssue(
        store.Counter,
        exclusive.AcquisitionFailed(exclusive.Busy),
      ),
    ])
  assert string.contains(store.error_message(error), "store is in use")
  let assert Ok(Nil) = store.close(client)
  let assert Error(store.OwnerStopped(_)) = store.close(client)
  let assert Error(store.OwnerStopped(_)) = store.get_note(client, 1)
  let assert Error(store.OwnerStopped(_)) = store.list_notes(client)
  let assert Error(store.OwnerStopped(_)) = store.list_note_summaries(client)
  let assert Ok(next) = store.open_in(path)
  let assert Ok(note) = store.get_note(next, 1)
  assert note.body == "body"
  let assert Ok(2) = store.create_note(next, "two", "next")
  let assert Ok(Nil) = store.close(next)
  helper.assert_no_protocol_leaks()
  let assert Ok(Nil) = simplifile.delete(path)
  Nil
}

pub fn later_open_failure_unwinds_counter_test() {
  let path = helper.directory()
  let assert Ok(Nil) = simplifile.create_directory_all(path)
  let assert Ok(Nil) = simplifile.write(path <> "/notes.dets", "not DETS")
  let assert Error(store.Sessions([
    store.SessionIssue(
      store.Notes,
      exclusive.SessionFailed(exclusive.OpenFailure(slate.NotADetsFile(_))),
    ),
  ])) = store.open_in(path)
  let assert Ok(Nil) = simplifile.delete(path <> "/notes.dets")
  // No retry: failed startup must have finished cleanup before its reply.
  let assert Ok(client) = store.open_in(path)
  let assert Ok(Nil) = store.close(client)
  helper.assert_no_protocol_leaks()
  let assert Ok(Nil) = simplifile.delete(path)
  Nil
}

pub fn directory_failure_is_typed_test() {
  let path = helper.directory()
  let assert Ok(Nil) = simplifile.write(path, "not a directory")
  let assert Error(store.Directory(_)) = store.open_in(path)
  let assert Ok(Nil) = simplifile.delete(path)
  Nil
}

pub fn missing_note_remains_not_found_test() {
  use client, _path <- helper.with_store
  assert store.get_note(client, 19) == Error(store.Storage(slate.NotFound))
  assert store.update_note(client, 19, "missing")
    == Error(store.Storage(slate.NotFound))
  assert store.delete_note(client, 19) == Error(store.Storage(slate.NotFound))
  assert store.toggle_tag(client, 19, "ghost")
    == Error(store.Storage(slate.NotFound))
  assert store.get_tags(client, 19) == Ok([])
  assert store.get_history(client, 19) == Ok([])
}

pub fn parent_lifetime_releases_store_test() {
  parent_lifetime(False)
}

pub fn killed_parent_releases_store_test() {
  parent_lifetime(True)
}

fn parent_lifetime(kill: Bool) {
  let path = helper.directory()
  let ready = process.new_subject()
  let parent =
    process.spawn_unlinked(fn() {
      let stop = process.new_subject()
      let assert Ok(client) = store.open_in(path)
      let assert Ok(1) = store.create_note(client, "title", "kept")
      process.send(ready, #(client, stop))
      process.receive_forever(stop)
    })
  let monitor = process.monitor(parent)
  let assert Ok(#(client, stop)) = process.receive(ready, 5000)
  case kill {
    True -> process.kill(parent)
    False -> process.send(stop, Nil)
  }
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(5000)
  process.demonitor_process(monitor)
  // Do not call close: only the parent monitor can end this store's lifetime.
  helper.await_stopped(client, 5000)
  let assert Ok(next) = store.open_in(path)
  let assert Ok(note) = store.get_note(next, 1)
  assert note.body == "kept"
  let assert Ok(Nil) = store.close(next)
  helper.assert_no_protocol_leaks()
  let assert Ok(Nil) = simplifile.delete(path)
  Nil
}

pub fn calls_do_not_consume_unrelated_monitor_messages_test() {
  use client, _path <- helper.with_store
  let exit = process.new_subject()
  let child =
    process.spawn_unlinked(fn() {
      let stop = process.new_subject()
      process.send(exit, stop)
      process.receive_forever(stop)
    })
  let monitor = process.monitor(child)
  let assert Ok(stop) = process.receive(exit, 5000)
  process.send(stop, Nil)
  list.each(list.repeat(Nil, 20), fn(_) {
    assert store.get_note(client, 1) == Error(store.Storage(slate.NotFound))
  })
  let assert Ok(process.ProcessDown(_, _, process.Normal)) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(5000)
  process.demonitor_process(monitor)
  helper.assert_no_protocol_leaks()
}

pub fn fourth_open_failure_unwinds_all_earlier_scopes_test() {
  let path = helper.directory()
  let assert Ok(Nil) = simplifile.create_directory_all(path)
  let assert Ok(Nil) = simplifile.write(path <> "/history.dets", "not DETS")
  let assert Error(store.Sessions([
    store.SessionIssue(
      store.History,
      exclusive.SessionFailed(exclusive.OpenFailure(slate.NotADetsFile(_))),
    ),
  ])) = store.open_in(path)
  let assert Ok(Nil) = simplifile.delete(path <> "/history.dets")
  let assert Ok(client) = store.open_in(path)
  let assert Ok(Nil) = store.close(client)
  let assert Ok(Nil) = simplifile.delete(path)
  helper.assert_no_protocol_leaks()
}

pub fn concurrent_operations_retain_all_acknowledged_bodies_test() {
  use client, _path <- helper.with_store
  let assert Ok(1) = store.create_note(client, "title", "original")
  let replies = process.new_subject()
  let bodies =
    list.repeat(Nil, 20)
    |> list.index_map(fn(_, i) { string.inspect(i) })
  list.each(bodies, fn(body) {
    process.spawn_unlinked(fn() {
      process.send(replies, store.update_note(client, 1, body))
    })
    Nil
  })
  list.each(bodies, fn(_) {
    let assert Ok(Ok(Nil)) = process.receive(replies, 5000)
    Nil
  })
  let assert Ok(current) = store.get_note(client, 1)
  let assert Ok(history) = store.get_history(client, 1)
  let retained = [current.body, ..list.map(history, fn(r) { r.body })]
  assert list.length(retained) == 21
  list.each(["original", ..bodies], fn(body) {
    assert list.count(retained, fn(saved) { saved == body }) == 1
  })
}

pub fn cleanup_attempts_all_scopes_and_retains_failures_test() {
  helper.run_case(helper.CleanupFailures, helper.directory())
}

pub fn nested_primary_and_cleanup_failures_survive_test() {
  helper.run_case(helper.NestedStartupFailure, helper.directory())
}

pub fn retry_after_tag_delete_failure_test() {
  helper.run_case(helper.RetryTags, helper.directory())
}

pub fn retry_after_history_delete_failure_test() {
  helper.run_case(helper.RetryHistory, helper.directory())
}

pub fn concurrent_updates_are_serialized_test() {
  helper.run_case(helper.SerialUpdates, helper.directory())
}

pub fn concurrent_update_delete_is_ordered_test() {
  helper.run_case(helper.UpdateThenDelete, helper.directory())
}

pub fn owner_death_during_request_test() {
  helper.run_case(helper.OwnerDiesDuringRequest, helper.directory())
}

pub fn owner_death_during_close_test() {
  helper.run_case(helper.OwnerDiesDuringClose, helper.directory())
}

pub fn owner_death_during_startup_test() {
  helper.run_case(helper.OwnerDiesDuringStartup, helper.directory())
}

pub fn native_unavailable_does_not_fall_back_test() {
  helper.run_case(helper.NativeUnavailable, helper.directory())
}

pub fn parent_death_during_cleanup_keeps_diagnostic_test() {
  helper.run_case(helper.ParentDiesDuringCleanup, helper.directory())
}

pub fn occupied_web_port_is_handled_and_store_closed_test() {
  helper.run_case(helper.WebBusy, helper.directory())
}

pub fn terminal_startup_exit_is_handled_and_store_closed_test() {
  helper.run_case(helper.TuiStartupExit, helper.directory())
}

pub fn web_runtime_exit_is_handled_and_store_closed_test() {
  helper.run_case(helper.WebRuntimeExit, helper.directory())
}

pub fn terminal_runtime_exit_is_handled_and_store_closed_test() {
  helper.run_case(helper.TuiRuntimeExit, helper.directory())
}

pub fn cli_create_numeric_title_and_legacy_save_dispatch_test() {
  helper.run_case(helper.CliCommands, helper.directory())
}

pub fn cli_failures_exit_after_cleanup_and_successes_return_test() {
  helper.cli_outcomes(helper.directory())
}

pub fn cli_actual_output_escapes_controls_without_changing_storage_test() {
  helper.cli_actual_output(helper.directory())
}

pub fn lifecycle_parent_exit_closes_application_and_store_test() {
  let path = helper.directory()
  let ready = process.new_subject()
  let parent =
    process.spawn_unlinked(fn() {
      lifecycle.run(path, fn(client) {
        let assert Ok(1) = store.create_note(client, "title", "kept")
        let child = process.spawn(fn() { process.sleep_forever() })
        process.send(ready, #(process.self(), child))
        Ok(child)
      })
    })
  let assert Ok(#(worker, child)) = process.receive(ready, 5000)
  let worker_monitor = process.monitor(worker)
  let child_monitor = process.monitor(child)
  process.kill(parent)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(worker_monitor, fn(down) { down })
    |> process.selector_receive(5000)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(child_monitor, fn(down) { down })
    |> process.selector_receive(5000)
  process.demonitor_process(worker_monitor)
  process.demonitor_process(child_monitor)
  let assert Ok(client) = store.open_in(path)
  let assert Ok(note) = store.get_note(client, 1)
  assert note.body == "kept"
  let assert Ok(Nil) = store.close(client)
  let assert Ok(Nil) = simplifile.delete(path)
  helper.assert_no_protocol_leaks()
}
