import gleam/otp/actor
import kanbeam/storage.{type Failure}

@external(erlang, "kanbeam_room_sup", "start")
pub fn start() -> actor.StartResult(Nil)

@external(erlang, "kanbeam_room", "run")
pub fn run(
  board: String,
  command: fn() -> Result(a, Failure),
) -> Result(a, Failure)

@external(erlang, "kanbeam_room", "join")
pub fn join(board: String, user: String) -> Result(Int, Failure)

@external(erlang, "kanbeam_room", "changed")
pub fn changed(board: String) -> Nil
