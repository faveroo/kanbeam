import envoy
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/int
import gleam/option
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import gleam/uri
import kanbeam/auth
import kanbeam/beam/rooms
import kanbeam/github_worker
import kanbeam/maintenance
import kanbeam/socket
import kanbeam/web
import mist
import pog
import wisp/wisp_mist

pub fn main() {
  let assert Ok(url) = envoy.get("DATABASE_URL") as "Configure DATABASE_URL"
  let assert Ok(origin) = envoy.get("APP_ORIGIN") as "Configure APP_ORIGIN"
  let assert Ok(address) = uri.parse(origin)
  let assert True =
    string.starts_with(origin, "https://")
    || {
      address.host == option.Some("127.0.0.1")
      || address.host == option.Some("localhost")
    }
    && string.starts_with(origin, "http://")
    as "Use HTTPS or local HTTP"
  let assert Ok(port) = envoy.get("PORT") |> result.unwrap("8000") |> int.parse
  let name = process.new_name("kanbeam_db")
  let assert Ok(config) = pog.url_config(name, url) as "Invalid database URL"
  let db = pog.named_connection(name)
  let secret = auth.token()
  let handler = fn(req: request.Request(mist.Connection)) {
    case req.method, request.path_segments(req) {
      http.Get, ["live", id] -> socket.upgrade(req, db, origin, id)
      _, _ -> {
        let peer =
          mist.get_connection_info(req.body)
          |> result.map(fn(info) { mist.ip_address_to_string(info.ip_address) })
          |> result.unwrap("unknown")
        wisp_mist.handler(web.handle(_, db, origin, peer), secret)(req)
      }
    }
  }
  let server =
    mist.new(handler)
    |> mist.bind(envoy.get("BIND_ADDRESS") |> result.unwrap("127.0.0.1"))
    |> mist.port(port)
  let assert Ok(_) =
    supervisor.new(supervisor.RestForOne)
    |> supervisor.add(pog.supervised(config))
    |> supervisor.add(supervision.supervisor(rooms.start))
    |> supervisor.add(supervision.worker(fn() { maintenance.start(db) }))
    |> supervisor.add(supervision.worker(fn() { github_worker.start(db) }))
    |> supervisor.add(mist.supervised(server))
    |> supervisor.start()
  process.sleep_forever()
}
