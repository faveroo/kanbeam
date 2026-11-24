import gleam/erlang/process
import gleam/otp/actor
import kanbeam/domain/board_state

pub type BoardMessage {
  GetState(reply_to: process.Subject(board_state.BoardState))
  Stop
}

fn handle_message(
  state: board_state.BoardState,
  message: BoardMessage,
) -> actor.Next(board_state.BoardState, BoardMessage) {
  case message {
    GetState(reply_to) -> {
      process.send(reply_to, state)
      actor.continue(state)
    }
    Stop -> actor.stop()
  }
}

pub fn start(
  initial_state: board_state.BoardState,
) -> actor.StartResult(process.Subject(BoardMessage)) {
  actor.new(initial_state)
  |> actor.on_message(handle_message)
  |> actor.start()
}
