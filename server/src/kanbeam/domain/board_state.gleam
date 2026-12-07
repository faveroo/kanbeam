import gleam/list
import kanbeam/domain/board
import kanbeam/domain/column
import kanbeam/domain/task

pub opaque type BoardState {
  BoardState(
    board: board.Board,
    columns: List(column.Column),
    tasks: List(task.Task),
  )
}

pub type BoardStateError {
  InvalidColumn
  InvalidTask
}

pub type RenameTaskError {
  TaskNotFound
  InvalidTitle
}

pub fn new(
  board: board.Board,
  columns: List(column.Column),
  tasks: List(task.Task),
) -> Result(BoardState, BoardStateError) {
  case
    list.all(columns, fn(current_column) {
      column.board_id(current_column) == board.id(board)
    })
  {
    False -> Error(InvalidColumn)
    True -> {
      let valid_tasks =
        list.all(tasks, fn(current_task) {
          list.any(columns, fn(current_column) {
            task.column_id(current_task) == column.id(current_column)
          })
        })

      case valid_tasks {
        False -> Error(InvalidTask)
        True -> Ok(BoardState(board:, columns:, tasks:))
      }
    }
  }
}

pub fn rename_task(
  state: BoardState,
  task_id: task.TaskId,
  new_title: String,
) -> Result(BoardState, RenameTaskError) {
  case list.find(state.tasks, fn(current) { task.id(current) == task_id }) {
    Error(_) -> Error(TaskNotFound)
    Ok(found) -> {
      case task.rename(found, new_title) {
        Error(_) -> Error(InvalidTitle)

        Ok(renamed) -> {
          let updated_tasks =
            list.map(state.tasks, fn(current) {
              case task.id(current) == task_id {
                True -> renamed
                False -> current
              }
            })

          Ok(BoardState(..state, tasks: updated_tasks))
        }
      }
    }
  }
}

pub fn board(state: BoardState) -> board.Board {
  state.board
}

pub fn columns(state: BoardState) -> List(column.Column) {
  state.columns
}

pub fn tasks(state: BoardState) -> List(task.Task) {
  state.tasks
}
