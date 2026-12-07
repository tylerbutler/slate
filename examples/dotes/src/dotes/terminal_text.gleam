import gleam/int
import gleam/list
import gleam/string

/// Escape terminal controls while keeping newlines, tabs, and normal Unicode.
/// Use this for display only, not for stored values or input events.
pub fn escape(text: String) -> String {
  text
  |> string.to_utf_codepoints
  |> list.map(fn(codepoint) {
    let value = string.utf_codepoint_to_int(codepoint)
    case
      value < 32 && value != 10 && value != 9 || value >= 127 && value <= 159
    {
      True ->
        "\\x"
        <> string.pad_start(string.lowercase(int.to_base16(value)), 2, "0")
      False -> string.from_utf_codepoints([codepoint])
    }
  })
  |> string.concat
}
