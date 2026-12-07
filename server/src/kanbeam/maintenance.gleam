import gleam/dynamic/decode
import gleam/erlang/process
import gleam/otp/actor
import kanbeam/storage
import pog
import wisp

pub fn start(db: pog.Connection) {
  actor.new_with_initialiser(1000, fn(subject) {
    let _ = process.send_after(subject, 60_000, Nil)
    Ok(actor.initialised(subject) |> actor.returning(subject))
  })
  |> actor.on_message(fn(subject, _) {
    let cleaned =
      storage.rows(
        db,
        "with expired as (delete from sessions where expires_at<=now())
      delete from login_limits where until_at<=now()",
        [],
        decode.success(Nil),
      )
    case cleaned {
      Error(_) -> wisp.log_warning("Expired session cleanup will retry")
      Ok(_) -> Nil
    }
    let _ = process.send_after(subject, 600_000, Nil)
    actor.continue(subject)
  })
  |> actor.start()
}
