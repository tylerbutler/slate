import dotes/lifecycle
import dotes/request
import dotes/store.{type Note, type NoteSummary, type Revision, type Store}
import dotes/terminal_text
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import shore
import shore/key
import shore/layout
import shore/style
import shore/ui

// --- Types ---

/// The screen currently shown in the terminal.
pub type Screen {
  NoteList
  NoteDetail(id: Int)
  NoteCreate
  NoteEdit(id: Int)
  ConfirmDelete(id: Int)
}

/// A status message and its meaning.
pub type Status {
  NoStatus
  Success(String)
  Failure(String)
}

/// Terminal state, separate from commands so updates can be tested directly.
pub type Model {
  Model(
    store: Store,
    request: request.Id,
    pending_action: Option(Message),
    screen: Screen,
    notes: List(#(Int, NoteSummary)),
    listing_warning: Option(String),
    selected_index: Int,
    detail_note: Result(Note, Nil),
    detail_tags: Result(List(String), store.Error),
    detail_history: Result(List(Revision), store.Error),
    detail_loading: Bool,
    title_input: String,
    body_input: String,
    tag_input: String,
    status: Status,
  )
}

/// Input events and note-specific command results.
pub type Message {
  // Async results
  NotesLoaded(request.Id, Result(store.Listing(NoteSummary), String))
  NoteDetailLoaded(request.Id, Int, Result(store.Detail, String))
  NoteCreated(request.Id, Result(Int, String))
  NoteUpdated(request.Id, Int, Result(Nil, String))
  NoteDeleted(request.Id, Result(Nil, String))
  TagToggled(request.Id, Int, Result(Bool, String))
  // Navigation
  GoToList
  GoToCreate
  GoToDetail(Int)
  GoToEdit(Int)
  AskDelete(Int)
  CancelDelete
  // List cursor
  SelectUp
  SelectDown
  // Form input
  TitleChanged(String)
  BodyChanged(String)
  TagChanged(String)
  // Actions
  SubmitCreate
  SubmitEdit(Int)
  SubmitToggleTag(Int)
  ConfirmDeleteNote(Int)
}

// --- Main ---

pub fn main() -> Nil {
  lifecycle.run(".dotes", start_terminal)
}

fn start_terminal(store: Store) -> Result(process.Pid, String) {
  let exit = process.new_subject()
  let started =
    shore.spec(
      init: fn() { init(store) },
      view: view,
      update: update,
      exit: exit,
      keybinds: shore.default_keybinds(),
      redraw: shore.on_timer(100),
    )
    |> shore.start
  case started {
    Error(_) -> Error("Cannot start the dotes terminal")
    Ok(actor) ->
      process.subject_owner(actor)
      |> result.map_error(fn(_) { "The dotes terminal has no owner" })
  }
}

// --- Init ---

/// Create the terminal state and its initial load command.
pub fn init(store: Store) -> #(Model, List(fn() -> Message)) {
  let model =
    Model(
      store: store,
      request: request.new(),
      pending_action: None,
      screen: NoteList,
      notes: [],
      listing_warning: None,
      selected_index: 0,
      detail_note: Error(Nil),
      detail_tags: Ok([]),
      detail_history: Ok([]),
      detail_loading: False,
      title_input: "",
      body_input: "",
      tag_input: "",
      status: NoStatus,
    )
  #(model, [load_notes_command(store, model.request)])
}

// --- Commands ---

fn load_notes_command(store: Store, context: request.Id) -> fn() -> Message {
  fn() {
    case store.list_note_summaries(store) {
      Ok(notes) -> NotesLoaded(context, Ok(notes))
      Error(error) -> NotesLoaded(context, Error(store.error_message(error)))
    }
  }
}

fn load_detail_command(
  store: Store,
  id: Int,
  context: request.Id,
) -> fn() -> Message {
  fn() {
    case store.get_detail(store, id) {
      Error(error) ->
        NoteDetailLoaded(context, id, Error(store.error_message(error)))
      Ok(detail) -> NoteDetailLoaded(context, id, Ok(detail))
    }
  }
}

fn create_note_command(
  store: Store,
  title: String,
  body: String,
  context: request.Id,
) -> fn() -> Message {
  fn() {
    case store.create_note(store, title: title, body: body) {
      Ok(id) -> NoteCreated(context, Ok(id))
      Error(error) -> NoteCreated(context, Error(store.error_message(error)))
    }
  }
}

fn update_note_command(
  store: Store,
  id: Int,
  body: String,
  context: request.Id,
) -> fn() -> Message {
  fn() {
    case store.update_note(store, id: id, body: body) {
      Ok(Nil) -> NoteUpdated(context, id, Ok(Nil))
      Error(error) ->
        NoteUpdated(context, id, Error(store.error_message(error)))
    }
  }
}

fn toggle_tag_command(
  store: Store,
  id: Int,
  tag: String,
  context: request.Id,
) -> fn() -> Message {
  fn() {
    case store.toggle_tag(store, id: id, tag: tag) {
      Ok(added) -> TagToggled(context, id, Ok(added))
      Error(error) -> TagToggled(context, id, Error(store.error_message(error)))
    }
  }
}

fn delete_note_command(
  store: Store,
  id: Int,
  context: request.Id,
) -> fn() -> Message {
  fn() {
    case store.delete_note(store, id) {
      Ok(Nil) -> NoteDeleted(context, Ok(Nil))
      Error(error) -> NoteDeleted(context, Error(store.error_message(error)))
    }
  }
}

// --- Update ---

/// Apply an event without running its returned commands.
pub fn update(
  model: Model,
  message: Message,
) -> #(Model, List(fn() -> Message)) {
  case message {
    NoteDetailLoaded(context, _, _) | TagToggled(context, _, _) ->
      case request.same_request(context, model.request) {
        False -> #(model, [])
        True ->
          update_current(
            Model(
              ..model,
              request: request.next(model.request),
              pending_action: None,
            ),
            message,
          )
      }
    NotesLoaded(context, _)
    | NoteCreated(context, _)
    | NoteUpdated(context, _, _)
    | NoteDeleted(context, _) ->
      case context == model.request {
        False -> #(model, [])
        True ->
          update_current(
            Model(..model, request: request.next(context), pending_action: None),
            message,
          )
      }
    GoToList
    | GoToCreate
    | GoToDetail(_)
    | GoToEdit(_)
    | AskDelete(_)
    | CancelDelete ->
      update_current(
        Model(
          ..model,
          request: request.navigate(model.request),
          pending_action: None,
          detail_loading: False,
        ),
        message,
      )
    TitleChanged(value) ->
      update_input(model, message, value != model.title_input)
    BodyChanged(value) ->
      update_input(model, message, value != model.body_input)
    TagChanged(value) -> update_input(model, message, value != model.tag_input)
    SubmitToggleTag(_) if model.tag_input == "" -> #(model, [])
    SubmitCreate | SubmitEdit(_) | SubmitToggleTag(_) | ConfirmDeleteNote(_) ->
      case model.pending_action == Some(message) {
        True -> #(model, [])
        False ->
          update_current(
            Model(
              ..model,
              request: request.next(model.request),
              pending_action: Some(message),
            ),
            message,
          )
      }
    SelectUp | SelectDown -> update_current(model, message)
  }
}

fn update_input(
  model: Model,
  message: Message,
  changed: Bool,
) -> #(Model, List(fn() -> Message)) {
  case changed {
    False -> #(model, [])
    True ->
      update_current(
        Model(
          ..model,
          request: request.revise(model.request),
          pending_action: None,
        ),
        message,
      )
  }
}

fn refresh_detail(model: Model) -> List(fn() -> Message) {
  case model.screen {
    NoteDetail(id) if model.detail_loading -> [
      load_detail_command(model.store, id, model.request),
    ]
    NoteList | NoteCreate | NoteEdit(_) | ConfirmDelete(_) | NoteDetail(_) -> []
  }
}

fn update_current(
  model: Model,
  message: Message,
) -> #(Model, List(fn() -> Message)) {
  case message {
    // Data loaded
    NotesLoaded(_, Ok(listing)) -> {
      let index = clamp_index(model.selected_index, listing.notes)
      #(
        Model(
          ..model,
          notes: listing.notes,
          listing_warning: store.listing_warning(listing),
          selected_index: index,
        ),
        [],
      )
    }
    NotesLoaded(_, Error(error_message)) -> #(
      Model(..model, status: Failure(error_message)),
      [],
    )

    NoteDetailLoaded(_, id, result) ->
      case model.screen {
        NoteDetail(current_id) if current_id == id ->
          case result {
            Ok(store.Detail(note, tags, history)) -> #(
              Model(
                ..model,
                detail_note: Ok(note),
                detail_tags: tags,
                detail_history: history,
                detail_loading: False,
              ),
              [],
            )
            Error(error_message) -> #(
              Model(
                ..model,
                status: Failure(error_message),
                screen: NoteList,
                detail_loading: False,
              ),
              [load_notes_command(model.store, model.request)],
            )
          }
        NoteList
        | NoteCreate
        | NoteEdit(_)
        | ConfirmDelete(_)
        | NoteDetail(_) -> #(model, [])
      }

    // Navigation
    GoToList -> #(
      Model(
        ..model,
        screen: NoteList,
        title_input: "",
        body_input: "",
        tag_input: "",
        status: NoStatus,
      ),
      [load_notes_command(model.store, model.request)],
    )
    GoToCreate -> #(
      Model(
        ..model,
        screen: NoteCreate,
        title_input: "",
        body_input: "",
        status: NoStatus,
      ),
      [],
    )
    GoToDetail(id) -> #(
      Model(
        ..model,
        screen: NoteDetail(id),
        detail_note: Error(Nil),
        detail_tags: Ok([]),
        detail_history: Ok([]),
        detail_loading: True,
        tag_input: "",
        status: NoStatus,
      ),
      [load_detail_command(model.store, id, model.request)],
    )
    GoToEdit(id) -> {
      let body = case model.detail_note {
        Ok(note) -> note.body
        Error(_) -> ""
      }
      #(
        Model(..model, screen: NoteEdit(id), body_input: body, status: NoStatus),
        [],
      )
    }
    AskDelete(id) -> #(Model(..model, screen: ConfirmDelete(id)), [])
    CancelDelete -> #(Model(..model, screen: NoteList), [
      load_notes_command(model.store, model.request),
    ])

    // List cursor
    SelectUp -> #(
      Model(..model, selected_index: int.max(0, model.selected_index - 1)),
      [],
    )
    SelectDown -> {
      let last_index = int.max(0, list.length(model.notes) - 1)
      #(
        Model(
          ..model,
          selected_index: int.min(last_index, model.selected_index + 1),
        ),
        [],
      )
    }

    // Form input
    TitleChanged(value) -> #(Model(..model, title_input: value), [])
    BodyChanged(value) -> #(Model(..model, body_input: value), [])
    TagChanged(value) -> #(Model(..model, tag_input: value), [])

    // Actions
    SubmitCreate -> #(model, [
      create_note_command(
        model.store,
        model.title_input,
        model.body_input,
        model.request,
      ),
    ])
    SubmitEdit(id) -> #(model, [
      update_note_command(model.store, id, model.body_input, model.request),
    ])
    SubmitToggleTag(id) -> {
      case model.tag_input {
        "" -> #(model, [])
        tag -> #(model, [
          toggle_tag_command(model.store, id, tag, model.request),
        ])
      }
    }
    ConfirmDeleteNote(id) -> #(model, [
      delete_note_command(model.store, id, model.request),
    ])

    // Action results
    NoteCreated(_, Ok(id)) -> #(
      Model(
        ..model,
        screen: NoteList,
        title_input: "",
        body_input: "",
        status: Success("Created note #" <> int.to_string(id)),
      ),
      [load_notes_command(model.store, model.request)],
    )
    NoteCreated(_, Error(error_message)) -> #(
      Model(..model, status: Failure(error_message)),
      [],
    )

    NoteUpdated(_, id, result) ->
      case model.screen {
        NoteEdit(current_id) if current_id == id ->
          case result {
            Ok(Nil) -> #(
              Model(
                ..model,
                screen: NoteDetail(id),
                detail_note: Error(Nil),
                detail_loading: True,
                status: Success("Note updated"),
              ),
              [load_detail_command(model.store, id, model.request)],
            )
            Error(error_message) -> #(
              Model(..model, status: Failure(error_message)),
              [],
            )
          }
        NoteList
        | NoteCreate
        | NoteDetail(_)
        | ConfirmDelete(_)
        | NoteEdit(_) -> #(model, [])
      }

    NoteDeleted(_, Ok(Nil)) -> #(
      Model(
        ..model,
        screen: NoteList,
        selected_index: 0,
        status: Success("Note deleted"),
      ),
      [load_notes_command(model.store, model.request)],
    )
    NoteDeleted(_, Error(error_message)) -> #(
      Model(..model, status: Failure(error_message)),
      [],
    )

    TagToggled(context, id, result) ->
      case model.screen {
        NoteDetail(current_id) if current_id == id ->
          case result {
            Ok(added) -> {
              let message = case added {
                True -> "Tag added"
                False -> "Tag removed"
              }
              let tag_input = case context.revision == model.request.revision {
                True -> ""
                False -> model.tag_input
              }
              #(
                Model(
                  ..model,
                  tag_input: tag_input,
                  status: Success(message),
                  detail_loading: True,
                ),
                [
                  load_detail_command(model.store, id, model.request),
                ],
              )
            }
            Error(error_message) -> #(
              Model(..model, status: Failure(error_message)),
              refresh_detail(model),
            )
          }
        NoteList
        | NoteCreate
        | NoteEdit(_)
        | ConfirmDelete(_)
        | NoteDetail(_) -> #(model, [])
      }
  }
}

fn clamp_index(index: Int, notes: List(#(Int, NoteSummary))) -> Int {
  let last_index = int.max(0, list.length(notes) - 1)
  int.clamp(index, 0, last_index)
}

// --- View ---

/// Render the current terminal screen.
pub fn view(model: Model) -> shore.Node(Message) {
  case model.screen {
    NoteList -> view_list(model)
    NoteDetail(id) -> view_detail(model, id)
    NoteCreate -> view_create(model)
    NoteEdit(id) -> view_edit(model, id)
    ConfirmDelete(id) -> view_confirm_delete(model, id)
  }
}

fn view_list(model: Model) -> shore.Node(Message) {
  let content = case model.notes, model.listing_warning {
    [], None -> [ui.text("No notes yet. Press [n] to create one.")]
    [], Some(_) -> [ui.text("No readable notes.")]
    notes, _ ->
      list.index_map(notes, fn(pair, index) {
        let #(id, note) = pair
        let prefix = case index == model.selected_index {
          True -> " > "
          False -> "   "
        }
        let line =
          prefix
          <> "#"
          <> int.to_string(id)
          <> "  "
          <> terminal_text.escape(note.title)
          <> "  ("
          <> store.unix_seconds_to_rfc3339(note.created_at)
          <> ")"
        case index == model.selected_index {
          True -> ui.text_styled(line, Some(style.Cyan), None)
          False -> ui.text(line)
        }
      })
  }
  let warnings = case model.listing_warning {
    None -> []
    Some(warning) -> [ui.text(terminal_text.escape(warning))]
  }

  let selected_id = get_selected_id(model)

  let action_buttons = case selected_id {
    Ok(id) ->
      ui.row([
        ui.button("n new", key.Char("n"), GoToCreate),
        ui.button("enter open", key.Enter, GoToDetail(id)),
        ui.button("d delete", key.Char("d"), AskDelete(id)),
      ])
    Error(_) -> ui.row([ui.button("n new", key.Char("n"), GoToCreate)])
  }

  let children =
    list.flatten([
      content,
      warnings,
      [ui.hr(), action_buttons, view_exit_hint(), view_status(model)],
      [ui.keybind(key.Up, SelectUp), ui.keybind(key.Down, SelectDown)],
    ])

  ui.box(children, Some("dotes"))
  |> layout.center(style.Px(60), style.Fill)
}

fn view_detail(model: Model, id: Int) -> shore.Node(Message) {
  let title = "note #" <> int.to_string(id)
  case model.detail_note {
    Error(_) ->
      ui.box(
        [ui.text("Loading..."), ui.keybind(key.Esc, GoToList)],
        Some(title),
      )
      |> layout.center(style.Px(60), style.Fill)
    Ok(note) -> {
      let tags_string = case model.detail_tags {
        Ok([]) -> "(none)"
        Ok(tags) -> string.join(tags, ", ")
        Error(error) -> "Tags unavailable: " <> store.error_message(error)
      }

      let note_details = [
        ui.table_kv(style.Px(56), [
          ["Title", terminal_text.escape(note.title)],
          ["Body", terminal_text.escape(note.body)],
          ["Created", store.unix_seconds_to_rfc3339(note.created_at)],
          ["Tags", terminal_text.escape(tags_string)],
        ]),
      ]

      let history = case model.detail_history {
        Error(error) -> [
          ui.text("History unavailable: " <> store.error_message(error)),
        ]
        Ok([]) -> []
        Ok(revisions) -> [
          ui.br(),
          ui.text_styled(
            "History ("
              <> int.to_string(list.length(revisions))
              <> " revisions):",
            Some(style.Yellow),
            None,
          ),
          ..list.map(revisions, fn(revision: Revision) {
            ui.text(
              "  ["
              <> store.unix_seconds_to_rfc3339(revision.edited_at)
              <> "] "
              <> terminal_text.escape(revision.body),
            )
          })
        ]
      }

      let tag_row = [
        ui.hr(),
        ui.row([
          view_input("Tag", model.tag_input, style.Px(20), TagChanged, None),
          ui.button("t toggle", key.Char("t"), SubmitToggleTag(id)),
        ]),
      ]

      let actions = [
        ui.hr(),
        ui.row([
          ui.button("e edit", key.Char("e"), GoToEdit(id)),
          ui.button("d delete", key.Char("d"), AskDelete(id)),
          ui.button("esc back", key.Esc, GoToList),
        ]),
        view_exit_hint(),
        view_status(model),
      ]

      let children = list.flatten([note_details, history, tag_row, actions])

      ui.box(children, Some(title))
      |> layout.center(style.Px(60), style.Fill)
    }
  }
}

fn view_create(model: Model) -> shore.Node(Message) {
  ui.box(
    [
      view_input("Title", model.title_input, style.Px(50), TitleChanged, None),
      view_input(
        "Body",
        model.body_input,
        style.Px(50),
        BodyChanged,
        Some(SubmitCreate),
      ),
      ui.hr(),
      ui.row([
        ui.button("enter save", key.Enter, SubmitCreate),
        ui.button("esc cancel", key.Esc, GoToList),
      ]),
      view_exit_hint(),
      view_status(model),
    ],
    Some("new note"),
  )
  |> layout.center(style.Px(60), style.Fill)
}

fn view_edit(model: Model, id: Int) -> shore.Node(Message) {
  let title_text = case model.detail_note {
    Ok(note) -> note.title
    Error(_) -> ""
  }

  ui.box(
    [
      ui.text("Title: " <> terminal_text.escape(title_text)),
      view_input(
        "Body",
        model.body_input,
        style.Px(50),
        BodyChanged,
        Some(SubmitEdit(id)),
      ),
      ui.hr(),
      ui.row([
        ui.button("enter save", key.Enter, SubmitEdit(id)),
        ui.button("esc cancel", key.Esc, GoToDetail(id)),
      ]),
      view_exit_hint(),
      view_status(model),
    ],
    Some("edit note #" <> int.to_string(id)),
  )
  |> layout.center(style.Px(60), style.Fill)
}

fn view_confirm_delete(model: Model, id: Int) -> shore.Node(Message) {
  let note_title = case
    list.find(model.notes, fn(pair) {
      let #(note_id, _) = pair
      note_id == id
    })
  {
    Ok(#(_, note)) -> note.title
    Error(_) ->
      case model.detail_note {
        Ok(note) -> note.title
        Error(_) -> "?"
      }
  }

  ui.box(
    [
      ui.text("Delete \"" <> terminal_text.escape(note_title) <> "\"?"),
      ui.br(),
      ui.text("This will remove the note, its tags,"),
      ui.text("and all edit history."),
      ui.hr(),
      ui.row([
        ui.button("y delete", key.Char("y"), ConfirmDeleteNote(id)),
        ui.button("n cancel", key.Char("n"), CancelDelete),
      ]),
      view_exit_hint(),
      view_status(model),
      ui.keybind(key.Esc, CancelDelete),
    ],
    Some("delete note #" <> int.to_string(id)),
  )
  |> layout.center(style.Px(50), style.Px(10))
}

// --- Helpers ---

fn get_selected_id(model: Model) -> Result(Int, Nil) {
  model.notes
  |> list.drop(model.selected_index)
  |> list.first
  |> result.map(fn(pair) {
    let #(id, _) = pair
    id
  })
}

fn view_exit_hint() -> shore.Node(Message) {
  ui.text_styled("ctrl-x exit", Some(style.White), None)
}

fn view_input(
  label: String,
  value: String,
  width: style.Size,
  changed: fn(String) -> Message,
  submit: Option(Message),
) -> shore.Node(Message) {
  let escaped = terminal_text.escape(value)
  let hidden = escaped != value
  // Shore edits its rendered input value. Keep raw drafts in a masked input
  // and show an escaped preview, rather than saving escapes on the next edit.
  let input = case submit {
    None ->
      case hidden {
        True -> ui.input_hidden(label, value, width, changed)
        False -> ui.input(label, value, width, changed)
      }
    Some(message) ->
      ui.input_submit(label, value, width, changed, message, hidden)
  }
  case hidden {
    True -> ui.col([input, ui.text(label <> ": " <> escaped)])
    False -> input
  }
}

fn view_status(model: Model) -> shore.Node(Message) {
  case model.status {
    NoStatus -> ui.text("")
    Success(message) ->
      ui.text_styled(terminal_text.escape(message), Some(style.Green), None)
    Failure(message) ->
      ui.text_styled(terminal_text.escape(message), Some(style.Red), None)
  }
}
