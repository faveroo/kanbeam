import gleam/bytes_tree
import gleam/erlang/process
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/option.{Some}
import kanbeam/auth
import kanbeam/beam/rooms
import kanbeam/boards
import kanbeam/web
import mist
import pog

type Signal {
  Tick
  Changed
}

type Tag {
  KanbeamChanged
}

type State {
  State(tick: process.Subject(Signal), version: Int, online: Int)
}

pub fn upgrade(
  req: request.Request(mist.Connection),
  db: pog.Connection,
  origin: String,
  id: String,
) {
  let session = auth.digest(web.cookie(req))
  case web.trusted_origin(req, origin) {
    False ->
      response.new(403) |> response.set_body(mist.Bytes(bytes_tree.new()))
    True ->
      case boards.access(db, session, id) {
        Error(_) ->
          response.new(403) |> response.set_body(mist.Bytes(bytes_tree.new()))
        Ok(_) ->
          mist.websocket(
            req,
            on_init: fn(_) {
              let subject = process.new_subject()
              process.send(subject, Tick)
              let selector =
                process.new_selector()
                |> process.select(subject)
                |> process.select_record(KanbeamChanged, 1, fn(_) { Changed })
              #(State(subject, -1, -1), Some(selector))
            },
            handler: fn(state: State, msg, conn) {
              case msg {
                mist.Custom(signal) -> {
                  case signal {
                    Tick -> {
                      let _ = process.send_after(state.tick, 15_000, Tick)
                      Nil
                    }
                    Changed -> Nil
                  }
                  case boards.access(db, session, id) {
                    Error(_) -> mist.stop()
                    Ok(#(user, version)) ->
                      case rooms.join(id, user) {
                        Error(_) -> mist.stop()
                        Ok(count)
                          if version == state.version && count == state.online
                        -> mist.continue(state)
                        Ok(count) -> {
                          let frame =
                            json.object([
                              #("version", json.int(version)),
                              #("online", json.int(count)),
                            ])
                            |> json.to_string
                          case mist.send_text_frame(conn, frame) {
                            Error(_) -> mist.stop()
                            Ok(_) ->
                              mist.continue(
                                State(..state, version:, online: count),
                              )
                          }
                        }
                      }
                  }
                }
                _ -> mist.stop()
              }
            },
            on_close: fn(_) { Nil },
          )
      }
  }
}
