import dotes/web
import gleam/bytes_tree
import gleam/http/request
import gleam/http/response
import gleam/list
import mist

pub fn web_request_allowed_upgrade_test() -> Nil {
  list.each(["localhost:3000", "127.0.0.1:3000"], fn(host) {
    list.each(["http://localhost:3000", "http://127.0.0.1:3000"], fn(origin) {
      let response =
        web.guard_request(
          local_request("/ws", [
            #("host", host),
            #("origin", origin),
            #("upgrade", "websocket"),
          ]),
          fn() {
            response.new(101)
            |> response.set_body(mist.Bytes(bytes_tree.from_string("mount")))
          },
        )
      assert response.status == 101
      assert response.body == mist.Bytes(bytes_tree.from_string("mount"))
    })
  })
}

pub fn web_request_rejected_host_test() -> Nil {
  list.each(["/", "/lustre/runtime.mjs", "/ws", "/ws/", "/missing"], fn(path) {
    list.each(
      [
        [],
        [#("host", "evil.test:3000")],
        [#("host", "localhost")],
        [#("host", "localhost:3001")],
        [#("host", "localhost:3000.evil.test")],
        [#("host", "localhost.evil.test:3000")],
        [#("host", "localhost:3000, evil.test:3000")],
        [#("host", "localhost:3000"), #("host", "evil.test:3000")],
        [#("host", "evil.test:3000"), #("Host", "localhost:3000")],
        [#("host", "localhost:3000"), #("Host", "localhost:3000")],
      ],
      fn(headers) {
        assert_forbidden(path, [
          #("origin", "http://localhost:3000"),
          #("upgrade", "websocket"),
          #("x-forwarded-host", "localhost:3000"),
          ..headers
        ])
      },
    )
  })
}

pub fn web_request_rejected_origin_test() -> Nil {
  list.each(["/ws", "/ws/"], fn(path) {
    list.each(
      [
        [],
        [#("origin", "http://evil.test")],
        [#("origin", "null")],
        [#("origin", "http://localhost:3001")],
        [#("origin", "https://localhost:3000")],
        [#("origin", "http://localhost:3000.evil.test")],
        [#("origin", "http://localhost:3000/")],
        [#("origin", "http://localhost:3000 http://evil.test")],
        [#("origin", "http://localhost:3000"), #("origin", "http://evil.test")],
        [#("origin", "http://evil.test"), #("Origin", "http://localhost:3000")],
        [
          #("origin", "http://localhost:3000"),
          #("Origin", "http://localhost:3000"),
        ],
      ],
      fn(headers) {
        assert_forbidden(path, [
          #("host", "localhost:3000"),
          #("upgrade", "websocket"),
          ..headers
        ])
      },
    )
  })
}

pub fn web_request_http_without_origin_test() -> Nil {
  list.each(["localhost:3000", "127.0.0.1:3000"], fn(host) {
    list.each(["/", "/lustre/runtime.mjs", "/missing"], fn(path) {
      let response =
        web.guard_request(local_request(path, [#("host", host)]), fn() {
          response.new(200)
          |> response.set_body(mist.Bytes(bytes_tree.new()))
        })
      assert response.status == 200
    })
  })
}

fn local_request(
  path: String,
  headers: List(#(String, String)),
) -> request.Request(String) {
  let assert Ok(request) = request.to("http://localhost:3000" <> path)
  request.Request(..request, headers:)
}

fn assert_forbidden(path: String, headers: List(#(String, String))) -> Nil {
  let response =
    web.guard_request(local_request(path, headers), fn() {
      panic as "A rejected request reached the route handler"
    })
  assert response.status == 403
  assert response.body == mist.Bytes(bytes_tree.from_string("Forbidden"))
}
