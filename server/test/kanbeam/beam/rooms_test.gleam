import gleam/erlang/process
import gleeunit/should
import kanbeam/beam/rooms
import kanbeam/storage

pub fn room_preserves_results_and_recovers_after_worker_failure_test() {
  let assert Ok(supervisor) = rooms.start()
  rooms.run("delivery", fn() { Ok(17) }) |> should.equal(Ok(17))
  rooms.run("delivery", fn() -> Result(Int, storage.Failure) {
    Error(storage.Stale)
  })
  |> should.equal(Error(storage.Stale))
  rooms.run("delivery", fn() -> Result(Int, storage.Failure) {
    panic as "test worker exit"
  })
  |> should.equal(Error(storage.Unavailable))
  rooms.run("delivery", fn() { Ok(18) }) |> should.equal(Ok(18))
  process.unlink(supervisor.pid)
  process.kill(supervisor.pid)
}
