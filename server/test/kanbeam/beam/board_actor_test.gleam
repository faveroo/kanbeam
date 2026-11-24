import gleam/erlang/process
import gleam/otp/actor
import kanbeam/beam/board_actor
import kanbeam/domain/board
import kanbeam/domain/board_state

pub fn board_actor_returns_initial_state_test() {
  let assert Ok(board) = board.new("1", "Test Board")
  let assert Ok(initial_state) = board_state.new(board, [], [])

  let assert Ok(started) = board_actor.start(initial_state)

  let reply_to = process.new_subject()

  let subject = started.data

  actor.send(subject, board_actor.GetState(reply_to:))

  let assert Ok(received_state) = process.receive(reply_to, 1000)
  assert received_state == initial_state

  actor.send(subject, board_actor.Stop)
}
