import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import kanbeam/beam/rooms
import kanbeam/domain/board
import kanbeam/domain/column
import kanbeam/domain/task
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

pub fn snapshot(
  db: pog.Connection,
  user: String,
  id: String,
) -> Result(String, Failure) {
  storage.scalar(
    db,
    "select jsonb_build_object('id',b.id,'title',b.title,'version',b.version,'role',m.role,
    'lanes',coalesce((select jsonb_agg(jsonb_build_object('id',l.id,'title',l.title,'tasks',
      coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'title',t.title,'description',t.description,
      'priority',t.priority,'assignee',coalesce(t.assignee,'')) order by t.position) from tasks t where t.lane_id=l.id),'[]'))
      order by l.position) from lanes l where l.board_id=b.id),'[]'),
    'members',(select jsonb_agg(jsonb_build_object('id',a.id,'name',a.name,'email',a.email,'role',p.role) order by a.name,a.id)
      from members p join accounts a on a.id=p.account_id where p.board_id=b.id),
    'history',coalesce((select jsonb_agg(to_jsonb(h) order by h.version desc) from (select c.version,c.action,c.subject,a.name,
      to_char(c.created_at at time zone 'UTC','YYYY-MM-DD HH24:MI') as date from changes c join accounts a on a.id=c.account_id
      where c.board_id=b.id order by c.version desc limit 30) h),'[]'))::text
    from boards b join members m on m.board_id=b.id and m.account_id=$1 where b.id=$2",
    [pog.text(user), pog.text(id)],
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
  use value <- result.try(
    board.new("new", title) |> result.replace_error(storage.Invalid),
  )
  storage.scalar(db, "select create_board($1,$2,$3)", [
    pog.text(user),
    pog.text(key),
    pog.text(board.name(value)),
  ])
}

// Use the same domain constructors as the in-memory board before submitting a command.
fn validate(kind: String, id: String, fields: Fields) -> Result(Nil, Failure) {
  use owner <- result.try(
    board.new(id, "board") |> result.replace_error(storage.Invalid),
  )
  let title = field(fields, "title")
  case kind {
    "board.rename" ->
      board.rename(owner, title)
      |> result.replace(Nil)
      |> result.replace_error(storage.Invalid)
    "lane.create" | "lane.rename" ->
      column.new("lane", board.id(owner), title, 0)
      |> result.replace(Nil)
      |> result.replace_error(storage.Invalid)
    "task.create" | "task.edit" -> {
      use priority <- result.try(case field(fields, "priority") {
        "low" -> Ok(task.Low)
        "medium" -> Ok(task.Medium)
        "high" -> Ok(task.High)
        _ -> Error(storage.Invalid)
      })
      let assert Ok(lane) = column.new("lane", board.id(owner), "lane", 0)
      task.new(
        "task",
        column.id(lane),
        title,
        field(fields, "description"),
        priority,
        0,
      )
      |> result.replace(Nil)
      |> result.replace_error(storage.Invalid)
    }
    _ -> Ok(Nil)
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
  use _ <- result.try(validate(kind, id, fields))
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
        storage.one(
          db,
          "select board_command($1,$2,$3,$4,$5,$6::text::jsonb)",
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
