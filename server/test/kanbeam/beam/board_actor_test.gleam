import gleam/erlang/process
import gleam/list
import gleam/otp/actor
import kanbeam/beam/board_actor
import kanbeam/domain/board
import kanbeam/domain/board_state
import kanbeam/domain/column
import kanbeam/domain/task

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

fn rename_fixture() -> #(
  board_state.BoardState,
  task.TaskId,
  task.TaskId,
  task.TaskId,
) {
  let assert Ok(parent) = board.new("board-1", "Development")
  let assert Ok(to_do) = column.new("todo", board.id(parent), "To do", 0)
  let assert Ok(doing) = column.new("doing", board.id(parent), "Doing", 1)
  let assert Ok(first) =
    task.new(
      "task-1",
      column.id(to_do),
      "Create API",
      "API description",
      task.High,
      0,
    )
  let assert Ok(second) =
    task.new(
      "task-2",
      column.id(to_do),
      "Write tests",
      "Test description",
      task.Medium,
      1,
    )
  let assert Ok(third) =
    task.new(
      "task-3",
      column.id(doing),
      "Build UI",
      "UI description",
      task.Low,
      0,
    )
  let assert Ok(state) =
    board_state.new(parent, [to_do, doing], [first, second, third])

  #(state, task.id(first), task.id(second), task.id(third))
}

fn rename(
  subject: process.Subject(board_actor.BoardMessage),
  task_id: task.TaskId,
  title: String,
) -> Result(Nil, board_state.RenameTaskError) {
  let reply_to = process.new_subject()
  process.send(subject, board_actor.RenameTask(task_id, title, reply_to))
  let assert Ok(result) = process.receive(reply_to, 1000)
  result
}

fn read_state(
  subject: process.Subject(board_actor.BoardMessage),
) -> board_state.BoardState {
  let reply_to = process.new_subject()
  process.send(subject, board_actor.GetState(reply_to))
  let assert Ok(state) = process.receive(reply_to, 1000)
  state
}

fn find_task(state: board_state.BoardState, task_id: task.TaskId) -> task.Task {
  let assert Ok(found) =
    list.find(board_state.tasks(state), fn(current) {
      task.id(current) == task_id
    })
  found
}

pub fn board_actor_renames_existing_task_test() {
  let #(initial_state, target, _, _) = rename_fixture()
  let assert Ok(started) = board_actor.start(initial_state)

  assert rename(started.data, target, "Update API") == Ok(Nil)

  let updated = read_state(started.data)
  assert task.title(find_task(updated, target)) == "Update API"
  assert task.title(find_task(initial_state, target)) == "Create API"

  process.send(started.data, board_actor.Stop)
}

pub fn board_actor_preserves_other_tasks_when_renaming_test() {
  let #(initial_state, target, other, third) = rename_fixture()
  let assert Ok(started) = board_actor.start(initial_state)

  assert rename(started.data, target, "Updated") == Ok(Nil)

  let updated = read_state(started.data)
  assert find_task(updated, other) == find_task(initial_state, other)
  assert find_task(updated, third) == find_task(initial_state, third)
  assert board_state.board(updated) == board_state.board(initial_state)
  assert board_state.columns(updated) == board_state.columns(initial_state)
  assert list.map(board_state.tasks(updated), task.id)
    == list.map(board_state.tasks(initial_state), task.id)

  process.send(started.data, board_actor.Stop)
}

pub fn board_actor_preserves_renamed_task_fields_test() {
  let #(initial_state, target, _, _) = rename_fixture()
  let assert Ok(started) = board_actor.start(initial_state)

  assert rename(started.data, target, "Updated") == Ok(Nil)

  let before = find_task(initial_state, target)
  let after = find_task(read_state(started.data), target)
  assert task.id(after) == task.id(before)
  assert task.column_id(after) == task.column_id(before)
  assert task.description(after) == task.description(before)
  assert task.priority(after) == task.priority(before)
  assert task.position(after) == task.position(before)

  process.send(started.data, board_actor.Stop)
}

pub fn board_actor_renames_task_in_another_column_test() {
  let #(initial_state, _, _, third) = rename_fixture()
  let assert Ok(started) = board_actor.start(initial_state)

  assert rename(started.data, third, "Completed UI") == Ok(Nil)

  let updated = read_state(started.data)
  assert task.title(find_task(updated, third)) == "Completed UI"
  assert task.column_id(find_task(updated, third))
    == task.column_id(find_task(initial_state, third))

  process.send(started.data, board_actor.Stop)
}

pub fn board_actor_trims_renamed_title_test() {
  let #(initial_state, target, _, _) = rename_fixture()
  let assert Ok(started) = board_actor.start(initial_state)

  assert rename(started.data, target, "  Updated API  ") == Ok(Nil)
  assert task.title(find_task(read_state(started.data), target))
    == "Updated API"

  process.send(started.data, board_actor.Stop)
}

pub fn board_actor_rejects_missing_task_and_keeps_state_test() {
  let #(initial_state, _, _, _) = rename_fixture()
  let assert Ok(started) = board_actor.start(initial_state)
  let assert Ok(parent) = board.new("another", "Another board")
  let assert Ok(other_column) =
    column.new("other", board.id(parent), "Other", 0)
  let assert Ok(missing) =
    task.new("missing", column.id(other_column), "Missing", "", task.Low, 0)

  assert rename(started.data, task.id(missing), "New title")
    == Error(board_state.TaskNotFound)
  assert read_state(started.data) == initial_state

  process.send(started.data, board_actor.Stop)
}

pub fn board_actor_rejects_empty_title_and_keeps_state_test() {
  let #(initial_state, target, _, _) = rename_fixture()
  let assert Ok(started) = board_actor.start(initial_state)

  assert rename(started.data, target, "") == Error(board_state.InvalidTitle)
  assert read_state(started.data) == initial_state

  process.send(started.data, board_actor.Stop)
}

pub fn board_actor_rejects_whitespace_title_and_keeps_state_test() {
  let #(initial_state, target, _, _) = rename_fixture()
  let assert Ok(started) = board_actor.start(initial_state)

  assert rename(started.data, target, "    ") == Error(board_state.InvalidTitle)
  assert read_state(started.data) == initial_state

  process.send(started.data, board_actor.Stop)
}

pub fn board_actor_keeps_successful_rename_after_invalid_command_test() {
  let #(initial_state, target, _, _) = rename_fixture()
  let assert Ok(started) = board_actor.start(initial_state)

  assert rename(started.data, target, "API version 2") == Ok(Nil)
  assert rename(started.data, target, "   ") == Error(board_state.InvalidTitle)
  assert task.title(find_task(read_state(started.data), target))
    == "API version 2"

  process.send(started.data, board_actor.Stop)
}

pub fn board_actor_processes_sequential_renames_test() {
  let #(initial_state, target, _, _) = rename_fixture()
  let assert Ok(started) = board_actor.start(initial_state)

  assert rename(started.data, target, "First rename") == Ok(Nil)
  assert rename(started.data, target, "Second rename") == Ok(Nil)

  let updated = read_state(started.data)
  assert task.title(find_task(updated, target)) == "Second rename"

  process.send(started.data, board_actor.Stop)
}

pub fn board_actor_can_rename_two_different_tasks_test() {
  let #(initial_state, first, second, third) = rename_fixture()
  let assert Ok(started) = board_actor.start(initial_state)

  assert rename(started.data, first, "API changed") == Ok(Nil)
  assert rename(started.data, third, "UI changed") == Ok(Nil)

  let updated = read_state(started.data)
  assert task.title(find_task(updated, first)) == "API changed"
  assert task.title(find_task(updated, second)) == "Write tests"
  assert task.title(find_task(updated, third)) == "UI changed"

  process.send(started.data, board_actor.Stop)
}

pub fn board_actor_accepts_same_title_test() {
  let #(initial_state, target, _, _) = rename_fixture()
  let assert Ok(started) = board_actor.start(initial_state)

  assert rename(started.data, target, "Create API") == Ok(Nil)
  assert read_state(started.data) == initial_state

  process.send(started.data, board_actor.Stop)
}
