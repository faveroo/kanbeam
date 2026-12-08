import gleam/dynamic/decode
import gleam/erlang/process
import gleam/otp/actor
import kanbeam/beam/rooms
import kanbeam/storage
import pog
import wisp

pub opaque type Work {
  CleanSessions
  ArchiveTasks
}

pub fn start(db: pog.Connection) {
  actor.new_with_initialiser(1000, fn(subject) {
    let _ = process.send_after(subject, 60_000, CleanSessions)
    let _ = process.send_after(subject, 1000, ArchiveTasks)
    Ok(actor.initialised(subject) |> actor.returning(subject))
  })
  |> actor.on_message(fn(subject, work) {
    let interval = case work {
      CleanSessions -> {
        let _ =
          storage.rows(
            db,
            "select github_clean_queue()::text",
            [],
            decode.success(Nil),
          )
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
        600_000
      }
      ArchiveTasks ->
        case
          storage.rows(
            db,
            "select board_id from archive_due_tasks(100)",
            [],
            decode.at([0], decode.string),
          )
        {
          Ok([board]) -> {
            rooms.changed(board)
            1000
          }
          Ok(_) -> 60_000
          Error(_) -> {
            wisp.log_warning("Task archival will retry")
            60_000
          }
        }
    }
    let _ = process.send_after(subject, interval, work)
    actor.continue(subject)
  })
  |> actor.start()
}
