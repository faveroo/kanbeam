import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import kanbeam/beam/rooms
import kanbeam/domain/label
import kanbeam/storage.{type Failure}
import pog

pub type Fields =
  List(#(String, String))

pub fn field(fields: Fields, key: String) -> String {
  list.key_find(fields, key) |> result.unwrap("")
}

pub type Summary {
  Summary(id: String, title: String, role: String, members: Int)
}

pub fn list_for(
  db: pog.Connection,
  user: String,
) -> Result(List(Summary), Failure) {
  let row = {
    use id <- decode.field(0, decode.string)
    use title <- decode.field(1, decode.string)
    use role <- decode.field(2, decode.string)
    use members <- decode.field(3, decode.int)
    decode.success(Summary(id, title, role, members))
  }
  storage.rows(
    db,
    "select b.id,b.title,m.role,(select count(*) from members p where p.board_id=b.id)
    from members m join boards b on b.id=m.board_id where m.account_id=$1 order by b.created_at desc,b.id",
    [pog.text(user)],
    row,
  )
}

fn selected_labels(fields: Fields) -> List(String) {
  field(fields, "labels")
  |> string.split(",")
  |> list.filter(fn(id) { string.byte_size(id) == 36 })
  |> list.take(50)
}

fn task_filters(query: Fields) -> String {
  [
    #("q", field(query, "q") |> string.trim |> string.slice(0, 120)),
    #("priority", field(query, "priority") |> string.slice(0, 6)),
    #("assignee", field(query, "assignee") |> string.slice(0, 36)),
  ]
  |> list.map(fn(pair) { #(pair.0, json.string(pair.1)) })
  |> json.object
  |> json.to_string
}

pub fn snapshot(db: pog.Connection, user: String, id: String, query: Fields) {
  storage.scalar(
    db,
    "select board_snapshot($1,$2,$3::text[],$4::text::jsonb) as snapshot
    where exists (select from members where board_id=$2 and account_id=$1)",
    [
      pog.text(user),
      pog.text(id),
      pog.array(pog.text, selected_labels(query)),
      pog.text(task_filters(query)),
    ],
  )
}

pub fn lane_page(
  db: pog.Connection,
  user: String,
  id: String,
  lane: String,
  query: Fields,
) {
  let after = int.parse(field(query, "after")) |> result.unwrap(-1)
  storage.scalar(
    db,
    "select (active_lane_page(b.id,l.id,$4,$5::text[],$6::text::jsonb) || jsonb_build_object('version',b.version))::text
     from boards b join members m on m.board_id=b.id and m.account_id=$1
     join lanes l on l.board_id=b.id and l.id=$3 where b.id=$2",
    [
      pog.text(user),
      pog.text(id),
      pog.text(lane),
      pog.int(after),
      pog.array(pog.text, selected_labels(query)),
      pog.text(task_filters(query)),
    ],
  )
}

pub fn task(db: pog.Connection, user: String, id: String, item: String, query) {
  storage.scalar(
    db,
    "select details from board_task_details($1,$2,$3,$4) as details where details is not null",
    [
      pog.text(user),
      pog.text(id),
      pog.text(item),
      pog.text(field(query, "before")),
    ],
  )
}

pub fn my_tasks(db: pog.Connection, user: String, query: Fields) {
  storage.scalar(db, "select my_task_page($1,$2)", [
    pog.text(user),
    pog.text(field(query, "after")),
  ])
}

pub fn notifications(db: pog.Connection, user: String, query: Fields) {
  storage.scalar(db, "select my_notification_page($1,$2,$3)", [
    pog.text(user),
    pog.text(field(query, "after")),
    pog.bool(field(query, "unread") == "true"),
  ])
}

pub fn read_notification(db: pog.Connection, user: String, id: String) {
  storage.scalar(
    db,
    "update task_notifications set read_at=coalesce(read_at,now())
      where recipient_id=$1 and id=$2 returning id",
    [pog.text(user), pog.text(id)],
  )
}

pub fn archive_page(
  db: pog.Connection,
  user: String,
  id: String,
  query: Fields,
) {
  storage.scalar(
    db,
    "select board_archive_page($1,$2,$3,$4,$5,$6,$7::text[])
     where exists (select from members where board_id=$2 and account_id=$1)",
    [
      pog.text(user),
      pog.text(id),
      pog.text(field(query, "after")),
      pog.text(string.slice(field(query, "q"), 0, 120)),
      pog.text(field(query, "lane")),
      pog.text(field(query, "priority")),
      pog.array(pog.text, selected_labels(query)),
    ],
  )
}

pub fn access(db: pog.Connection, session_hash: String, id: String) {
  let row = {
    use user <- decode.field(0, decode.string)
    use version <- decode.field(1, decode.int)
    decode.success(#(user, version))
  }
  storage.one(
    db,
    "select a.id,b.version from sessions s join accounts a on a.id=s.account_id and a.credential_version=s.credential_version
    join members m on m.account_id=a.id join boards b on b.id=m.board_id
    where s.token_hash=$1 and s.expires_at>now() and b.id=$2",
    [pog.text(session_hash), pog.text(id)],
    row,
  )
}

pub fn create(db: pog.Connection, user: String, key: String, title: String) {
  use title <- result.try(
    label.clean(title) |> result.replace_error(storage.Invalid),
  )
  storage.scalar(db, "select create_board($1,$2,$3)", [
    pog.text(user),
    pog.text(key),
    pog.text(title),
  ])
}

fn prepare(kind: String, fields: Fields) -> Result(Fields, Failure) {
  case kind {
    "board.rename"
    | "lane.create"
    | "lane.rename"
    | "task.create"
    | "task.edit"
    | "label.create"
    | "label.edit" -> {
      use title <- result.try(
        label.clean(field(fields, "title"))
        |> result.replace_error(storage.Invalid),
      )
      Ok(list.key_set(fields, "title", title))
    }
    _ -> Ok(fields)
  }
}

pub fn command(db: pog.Connection, user: String, id: String, fields: Fields) {
  let key = field(fields, "key")
  let kind = field(fields, "action")
  use version <- result.try(
    int.parse(field(fields, "version")) |> result.replace_error(storage.Invalid),
  )
  // A deletion receipt permits its original caller to retry after membership disappears.
  use _ <- result.try(
    storage.scalar(
      db,
      "select board_id from members where account_id=$1 and board_id=$2
    union all select board_id from board_receipts where account_id=$1 and board_id=$2 and command_id=$3 and kind='board.delete' and $4::text='board.delete' limit 1",
      [pog.text(user), pog.text(id), pog.text(key), pog.text(kind)],
    ),
  )
  use fields <- result.try(prepare(kind, fields))
  let args =
    fields
    |> list.filter(fn(pair) {
      !list.contains(["key", "version", "action"], pair.0)
    })
    |> list.map(fn(pair) { #(pair.0, json.string(pair.1)) })
    |> json.object
    |> json.to_string
  case string.byte_size(key) >= 16 && string.byte_size(key) <= 80 {
    False -> Error(storage.Invalid)
    True ->
      rooms.run(id, fn() {
        let statement = case kind {
          "label.create"
          | "label.edit"
          | "label.delete"
          | "task.label_add"
          | "task.label_remove" ->
            "select board_label_command($1,$2,$3,$4,$5,$6::text::jsonb)"
          "github.connect"
          | "github.configure"
          | "github.pause"
          | "github.resume"
          | "github.remove"
          | "github.import"
          | "github.create_issue"
          | "github.retry" ->
            "select board_github_command($1,$2,$3,$4,$5,$6::text::jsonb)"
          "github.triage_rule"
          | "github.triage_remove"
          | "github.triage_settings"
          | "github.triage_preview" ->
            "select board_github_triage_command($1,$2,$3,$4,$5,$6::text::jsonb)"
          "lane.flow"
          | "task.comment"
          | "checklist.add"
          | "checklist.toggle"
          | "checklist.edit"
          | "checklist.remove"
          | "checklist.apply"
          | "checklist.template_save"
          | "checklist.template_delete" ->
            "select board_task_workspace_command($1,$2,$3,$4,$5,$6::text::jsonb)"
          _ -> "select board_command($1,$2,$3,$4,$5,$6::text::jsonb)"
        }
        storage.one(
          db,
          statement,
          [
            pog.text(user),
            pog.text(id),
            pog.int(version),
            pog.text(key),
            pog.text(kind),
            pog.text(args),
          ],
          decode.at([0], decode.int),
        )
      })
  }
}
