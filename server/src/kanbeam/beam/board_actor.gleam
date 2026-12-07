import gleam/erlang/process
import gleam/otp/actor
import kanbeam/domain/board_state
import kanbeam/domain/task

pub type BoardMessage {
  GetState(reply_to: process.Subject(board_state.BoardState))
  RenameTask(
    task_id: task.TaskId,
    new_title: String,
    reply_to: process.Subject(Result(Nil, board_state.RenameTaskError)),
  )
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

    RenameTask(task_id, new_title, reply_to) -> {
      case board_state.rename_task(state, task_id, new_title) {
        Ok(updated_state) -> {
          process.send(reply_to, Ok(Nil))
          actor.continue(updated_state)
        }

        Error(error) -> {
          process.send(reply_to, Error(error))
          actor.continue(state)
        }
      }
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
