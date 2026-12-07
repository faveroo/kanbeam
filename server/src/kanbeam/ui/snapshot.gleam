import gleam/dynamic/decode as d
import gleam/json
import gleam/result
import kanbeam/storage

pub type Card {
  Card(
    id: String,
    title: String,
    description: String,
    priority: String,
    assignee: String,
  )
}

pub type Lane {
  Lane(id: String, title: String, tasks: List(Card))
}

pub type Member {
  Member(id: String, name: String, email: String, role: String)
}

pub type Change {
  Change(action: String, subject: String, author: String, date: String)
}

pub type Board {
  Board(
    id: String,
    title: String,
    version: Int,
    role: String,
    lanes: List(Lane),
    members: List(Member),
    history: List(Change),
  )
}

fn card() {
  use id <- d.field("id", d.string)
  use title <- d.field("title", d.string)
  use description <- d.field("description", d.string)
  use priority <- d.field("priority", d.string)
  use assignee <- d.field("assignee", d.string)
  d.success(Card(id, title, description, priority, assignee))
}

fn lane() {
  use id <- d.field("id", d.string)
  use title <- d.field("title", d.string)
  use tasks <- d.field("tasks", d.list(card()))
  d.success(Lane(id, title, tasks))
}

fn member() {
  use id <- d.field("id", d.string)
  use name <- d.field("name", d.string)
  use email <- d.field("email", d.string)
  use role <- d.field("role", d.string)
  d.success(Member(id, name, email, role))
}

fn change() {
  use action <- d.field("action", d.string)
  use subject <- d.field("subject", d.string)
  use author <- d.field("name", d.string)
  use date <- d.field("date", d.string)
  d.success(Change(action, subject, author, date))
}

pub fn parse(raw: String) {
  let decoder = {
    use id <- d.field("id", d.string)
    use title <- d.field("title", d.string)
    use version <- d.field("version", d.int)
    use role <- d.field("role", d.string)
    use lanes <- d.field("lanes", d.list(lane()))
    use members <- d.field("members", d.list(member()))
    use history <- d.field("history", d.list(change()))
    d.success(Board(id, title, version, role, lanes, members, history))
  }
  json.parse(raw, decoder) |> result.replace_error(storage.Unavailable)
}
