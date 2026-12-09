import gleam/dynamic/decode as d
import gleam/json
import gleam/option.{type Option}
import gleam/result
import kanbeam/storage

pub type Card {
  Card(
    id: String,
    title: String,
    description: String,
    priority: String,
    assignee: String,
    position: Int,
    labels: List(String),
    github: Option(ExternalIssue),
    github_request: Option(String),
    due_date: Option(String),
    completed: Option(String),
    blocked_reason: Option(String),
    stagnant: Bool,
    checklist_total: Int,
    checklist_done: Int,
  )
}

pub type ExternalIssue {
  ExternalIssue(repository: String, number: Int, status: String)
}

pub type Lane {
  Lane(
    id: String,
    title: String,
    tasks: List(Card),
    total: Int,
    next: Option(Int),
    completes: Bool,
    matched: Int,
    work_limit: Option(Int),
    stagnant_days: Option(Int),
  )
}

pub type Label {
  Label(id: String, name: String, color: String, description: String)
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
    labels: List(Label),
    archived: Int,
    archive_days: Option(Int),
  )
}

fn card() {
  use id <- d.field("id", d.string)
  use title <- d.field("title", d.string)
  use description <- d.field("description", d.string)
  use priority <- d.field("priority", d.string)
  use assignee <- d.field("assignee", d.string)
  use position <- d.field("position", d.int)
  use labels <- d.field("labels", d.list(d.string))
  use github <- d.field("github", d.optional(external_issue()))
  use github_request <- d.field("github_request", d.optional(d.string))
  use due_date <- d.field("due_date", d.optional(d.string))
  use completed <- d.field("completed", d.optional(d.string))
  use blocked_reason <- d.field("blocked_reason", d.optional(d.string))
  use stagnant <- d.field("stagnant", d.bool)
  use checklist_total <- d.field("checklist_total", d.int)
  use checklist_done <- d.field("checklist_done", d.int)
  d.success(Card(
    id,
    title,
    description,
    priority,
    assignee,
    position,
    labels,
    github,
    github_request,
    due_date,
    completed,
    blocked_reason,
    stagnant,
    checklist_total,
    checklist_done,
  ))
}

fn external_issue() {
  use repository <- d.field("repository", d.string)
  use number <- d.field("number", d.int)
  use status <- d.field("status", d.string)
  d.success(ExternalIssue(repository, number, status))
}

fn lane() {
  use id <- d.field("id", d.string)
  use title <- d.field("title", d.string)
  use tasks <- d.field("tasks", d.list(card()))
  use total <- d.field("total", d.int)
  use next <- d.field("next", d.optional(d.int))
  use completes <- d.field("completes", d.bool)
  use matched <- d.field("matched", d.int)
  use work_limit <- d.field("work_limit", d.optional(d.int))
  use stagnant_days <- d.field("stagnant_days", d.optional(d.int))
  d.success(Lane(
    id,
    title,
    tasks,
    total,
    next,
    completes,
    matched,
    work_limit,
    stagnant_days,
  ))
}

fn label() {
  use id <- d.field("id", d.string)
  use name <- d.field("name", d.string)
  use color <- d.field("color", d.string)
  use description <- d.field("description", d.string)
  d.success(Label(id, name, color, description))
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
    use labels <- d.field("labels", d.list(label()))
    use archived <- d.field("archived", d.int)
    use archive_days <- d.field("archive_days", d.optional(d.int))
    d.success(Board(
      id,
      title,
      version,
      role,
      lanes,
      members,
      history,
      labels,
      archived,
      archive_days,
    ))
  }
  json.parse(raw, decoder) |> result.replace_error(storage.Unavailable)
}
