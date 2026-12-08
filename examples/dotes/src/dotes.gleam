import argv
import dotes/store.{type Revision}
import dotes/terminal_text
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil

pub fn main() -> Nil {
  let outcome = case argv.load().arguments {
    ["create", title, body] -> command_create(title, body)
    ["save", first, second] -> command_save(first, second)
    ["show"] -> command_list()
    ["show", id_string] -> command_show(id_string)
    ["tag", id_string, tag] -> command_tag(id_string, tag)
    ["delete", id_string] -> command_delete(id_string)
    _ -> {
      print_usage()
      Ok(Nil)
    }
  }
  case outcome {
    Ok(Nil) -> Nil
    Error(messages) -> {
      list.each(messages, fn(message) {
        io.println_error(terminal_text.escape(message))
      })
      halt(1)
    }
  }
}

/// Run a function with an open store, closing it afterward.
fn with_store(
  callback: fn(store.Store) -> Result(Nil, List(String)),
) -> Result(Nil, List(String)) {
  case store.open() {
    Ok(store) -> {
      let command = callback(store)
      let cleanup =
        store.close(store)
        |> result.map_error(fn(error) {
          ["Error closing store: " <> store.error_message(error)]
        })
      case command, cleanup {
        Ok(Nil), Ok(Nil) -> Ok(Nil)
        Error(messages), Ok(Nil) | Ok(Nil), Error(messages) -> Error(messages)
        Error(primary), Error(closing) -> Error(list.append(primary, closing))
      }
    }
    Error(error) ->
      Error(["Error opening store: " <> store.error_message(error)])
  }
}

/// Parse a note ID and call the callback on success.
fn with_id(
  id_string: String,
  callback: fn(Int) -> Result(Nil, List(String)),
) -> Result(Nil, List(String)) {
  case int.parse(id_string) {
    Error(_) -> Error(["Error: '" <> id_string <> "' is not a valid note ID"])
    Ok(id) -> callback(id)
  }
}

fn command_error(error: store.Error) -> List(String) {
  ["Error: " <> store.error_message(error)]
}

fn command_create(title: String, body: String) -> Result(Nil, List(String)) {
  with_store(fn(store) {
    store.create_note(store, title: title, body: body)
    |> result.map(fn(id) { io.println("✓ Created note #" <> int.to_string(id)) })
    |> result.map_error(command_error)
  })
}

fn command_save(first: String, second: String) -> Result(Nil, List(String)) {
  case int.parse(first) {
    Ok(id) ->
      with_store(fn(store) {
        store.update_note(store, id: id, body: second)
        |> result.map(fn(_) {
          io.println("✓ Updated note #" <> int.to_string(id))
        })
        |> result.map_error(command_error)
      })
    Error(_) -> command_create(first, second)
  }
}

fn command_list() -> Result(Nil, List(String)) {
  with_store(fn(store) {
    case store.list_note_summaries(store) {
      Ok(listing) -> {
        case listing.notes, listing.decode_errors {
          [], [] ->
            io.println(
              "No notes yet. Create one with: dotes create \"Title\" \"Body\"",
            )
          [], [_, ..] -> io.println("No readable notes.")
          [_, ..], _ -> io.println("Notes:")
        }
        list.each(listing.notes, fn(pair) {
          let #(id, note) = pair
          io.println(
            "  #"
            <> int.to_string(id)
            <> "  "
            <> terminal_text.escape(note.title)
            <> "  ("
            <> store.unix_seconds_to_rfc3339(note.created_at)
            <> ")",
          )
        })
        case store.listing_warning(listing) {
          None -> Ok(Nil)
          Some(warning) -> Error([warning])
        }
      }
      Error(error) -> Error(command_error(error))
    }
  })
}

fn command_show(id_string: String) -> Result(Nil, List(String)) {
  with_id(id_string, fn(id) {
    with_store(fn(store) {
      case store.get_detail(store, id) {
        Error(error) -> Error(command_error(error))
        Ok(detail) -> {
          let note = detail.note
          io.println("Note #" <> int.to_string(id))
          io.println("Title:   " <> terminal_text.escape(note.title))
          io.println("Body:    " <> terminal_text.escape(note.body))
          io.println(
            "Created: " <> store.unix_seconds_to_rfc3339(note.created_at),
          )

          let tag_errors = case detail.tags {
            Ok([]) -> []
            Ok(tags) -> {
              io.println(
                "Tags:    " <> terminal_text.escape(string.join(tags, ", ")),
              )
              []
            }
            Error(error) -> ["Tags unavailable: " <> store.error_message(error)]
          }

          let history_errors = case detail.history {
            Ok([]) -> []
            Ok(revisions) -> {
              io.println(
                "\nHistory ("
                <> int.to_string(list.length(revisions))
                <> " revisions):",
              )
              list.each(revisions, fn(revision: Revision) {
                io.println(
                  "  ["
                  <> store.unix_seconds_to_rfc3339(revision.edited_at)
                  <> "] "
                  <> terminal_text.escape(revision.body),
                )
              })
              []
            }
            Error(error) -> [
              "History unavailable: " <> store.error_message(error),
            ]
          }
          case list.append(tag_errors, history_errors) {
            [] -> Ok(Nil)
            messages -> Error(messages)
          }
        }
      }
    })
  })
}

fn command_tag(id_string: String, tag: String) -> Result(Nil, List(String)) {
  with_id(id_string, fn(id) {
    with_store(fn(store) {
      case store.toggle_tag(store, id: id, tag: tag) {
        Ok(True) -> {
          io.println(
            "✓ Added tag '"
            <> terminal_text.escape(tag)
            <> "' to note #"
            <> int.to_string(id),
          )
          Ok(Nil)
        }
        Ok(False) -> {
          io.println(
            "✓ Removed tag '"
            <> terminal_text.escape(tag)
            <> "' from note #"
            <> int.to_string(id),
          )
          Ok(Nil)
        }
        Error(error) -> Error(command_error(error))
      }
    })
  })
}

fn command_delete(id_string: String) -> Result(Nil, List(String)) {
  with_id(id_string, fn(id) {
    with_store(fn(store) {
      store.delete_note(store, id)
      |> result.map(fn(_) {
        io.println("✓ Deleted note #" <> int.to_string(id))
      })
      |> result.map_error(command_error)
    })
  })
}

fn print_usage() -> Nil {
  io.println("dotes — a simple note-taking CLI powered by slate")
  io.println("")
  io.println("Usage:")
  io.println(
    "  dotes create \"Title\" \"Body\"  Create a new note (title is text)",
  )
  io.println("  dotes save <id> \"New body\"   Edit an existing note")
  io.println(
    "  dotes save \"Title\" \"Body\"    Legacy create (non-integer title)",
  )
  io.println("  dotes show                    List all notes")
  io.println(
    "  dotes show <id>               Show a note with tags and history",
  )
  io.println("  dotes tag <id> \"tag\"          Toggle a tag on a note")
  io.println("  dotes delete <id>             Delete a note and its data")
  io.println("")
  io.println(
    "Legacy save treats an integer first argument as an ID, even when quoted.",
  )
  io.println("Use create for all new notes, including numeric titles.")
}
