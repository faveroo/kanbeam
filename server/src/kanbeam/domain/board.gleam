import gleam/string
import kanbeam/domain/label

pub opaque type Board {
  Board(id: BoardId, name: String)
}

pub type BoardError {
  EmptyId
  EmptyName
}

pub opaque type BoardId {
  BoardId(id: String)
}

pub fn new(id: String, name: String) -> Result(Board, BoardError) {
  let name = label.clean(name)
  let id = string.trim(id) |> BoardId
  case string.is_empty(id.id), name {
    True, _ -> Error(EmptyId)
    _, Error(_) -> Error(EmptyName)
    False, Ok(name) -> Ok(Board(id, name))
  }
}

pub fn id(board: Board) -> BoardId {
  board.id
}

pub fn name(board: Board) -> String {
  board.name
}

pub fn rename(board: Board, new_name: String) -> Result(Board, BoardError) {
  case label.clean(new_name) {
    Error(_) -> Error(EmptyName)
    Ok(value) -> Ok(Board(..board, name: value))
  }
}
