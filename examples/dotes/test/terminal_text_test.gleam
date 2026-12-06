import dotes/terminal_text
import gleam/list
import gleam/string

pub fn terminal_text_controls_and_unicode_test() {
  let controls =
    list.repeat(Nil, 160)
    |> list.index_map(fn(_, value) { value })
    |> list.filter(fn(value) { value < 32 || value >= 127 })
    |> list.map(fn(value) {
      let assert Ok(codepoint) = string.utf_codepoint(value)
      codepoint
    })
    |> string.from_utf_codepoints
  assert terminal_text.escape(controls)
    == "\\x00\\x01\\x02\\x03\\x04\\x05\\x06\\x07\\x08\t\n"
    <> "\\x0b\\x0c\\x0d\\x0e\\x0f"
    <> "\\x10\\x11\\x12\\x13\\x14\\x15\\x16\\x17\\x18\\x19"
    <> "\\x1a\\x1b\\x1c\\x1d\\x1e\\x1f"
    <> "\\x7f\\x80\\x81\\x82\\x83\\x84\\x85\\x86\\x87\\x88\\x89"
    <> "\\x8a\\x8b\\x8c\\x8d\\x8e\\x8f"
    <> "\\x90\\x91\\x92\\x93\\x94\\x95\\x96\\x97\\x98\\x99"
    <> "\\x9a\\x9b\\x9c\\x9d\\x9e\\x9f"
  let normal = "café 世界 🙂 e\u{301}\n\t literal \\x1b"
  assert terminal_text.escape(normal) == normal
  assert terminal_text.escape("") == ""
}
