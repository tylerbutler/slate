//// Internal shared utilities for slate table modules.
////
//// This module is not part of the public API.

import gleam/dynamic/decode.{type Decoder, type Dynamic}
import gleam/list
import gleam/result
import slate

/// Decode a DETS tuple `{Key, Value}` using the given decoders.
pub fn tuple_decoder(
  key_decoder: Decoder(k),
  value_decoder: Decoder(v),
) -> Decoder(#(k, v)) {
  pair_decoder(key_decoder, value_decoder, fn(key, value) { #(key, value) })
}

/// Decode a value while checking the exact pair shape and both fields.
pub fn value_decoder(
  key_decoder: Decoder(k),
  value_decoder: Decoder(v),
) -> Decoder(v) {
  pair_decoder(key_decoder, value_decoder, fn(_, value) { value })
}

fn pair_decoder(
  key_decoder: Decoder(k),
  value_decoder: Decoder(v),
  combine: fn(k, v) -> a,
) -> Decoder(a) {
  let fields = {
    use key <- decode.field(0, key_decoder)
    use value <- decode.field(1, value_decoder)
    decode.success(combine(key, value))
  }
  use _ <- decode.then(decode.new_primitive_decoder(
    "2-element tuple",
    ffi_decode_pair,
  ))
  fields
}

@external(erlang, "slate_dets_ffi", "decode_pair")
fn ffi_decode_pair(
  data: Dynamic,
) -> Result(#(Dynamic, Dynamic), #(Dynamic, Dynamic))

/// Decode DETS entries with a prepared decoder, stopping at the first failure.
pub fn decode_entries(
  entries: List(Dynamic),
  decoder: Decoder(a),
) -> Result(List(a), slate.DetsError) {
  list.try_map(entries, fn(entry) {
    decode.run(entry, decoder)
    |> result.map_error(slate.DecodeErrors)
  })
}
