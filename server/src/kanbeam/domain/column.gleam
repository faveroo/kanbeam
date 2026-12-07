import gleam/string
import kanbeam/domain/board
import kanbeam/domain/label

pub opaque type ColumnId {
  ColumnId(id: String)
}

pub opaque type Column {
  Column(id: ColumnId, board_id: board.BoardId, name: String, position: Int)
}

pub type ColumnError {
  EmptyId
  EmptyName
  InvalidPosition
}

pub fn new(
  id: String,
  board_id: board.BoardId,
  name: String,
  position: Int,
) -> Result(Column, ColumnError) {
  let name = label.clean(name)
  let id = string.trim(id) |> ColumnId

  case string.is_empty(id.id), name, position < 0 {
    True, _, _ -> Error(EmptyId)
    _, Error(_), _ -> Error(EmptyName)
    _, _, True -> Error(InvalidPosition)
    False, Ok(name), False -> Ok(Column(id, board_id, name, position))
  }
}

pub fn id(column: Column) -> ColumnId {
  column.id
}

pub fn board_id(column: Column) -> board.BoardId {
  column.board_id
}

pub fn name(column: Column) -> String {
  column.name
}

pub fn position(column: Column) -> Int {
  column.position
}
