//// Run against a migrated test database with gleam run -m persisted_room_probe.

import envoy
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import kanbeam/auth
import kanbeam/beam/rooms
import kanbeam/boards
import kanbeam/storage
import pog

@external(erlang, "kanbeam_room_probe", "memory")
fn memory(board: String) -> Int

pub fn main() {
  let assert Ok(url) = envoy.get("DATABASE_URL")
  let name = process.new_name("probe")
  let assert Ok(config) = pog.url_config(name, url)
  let assert Ok(pool) = pog.start(config)
  let db = pool.data
  let assert Ok(_) = rooms.start()
  let email = auth.token() <> "@example.test"
  let assert Ok(user) =
    storage.scalar(
      db,
      "insert into accounts(email,name,password_hash,recovery_hash) values($1,'Probe','fixture','fixture') returning id",
      [pog.text(email)],
    )
  case envoy.get("BENCHMARK_ROOM_MEMORY") {
    Ok("1") ->
      list.each(
        [#(1000, 1000), #(4000, 6000), #(20_000, 30_000), #(2000, 100_000)],
        fn(size) { measure_room(db, user, size.0, size.1) },
      )
    _ -> check_restart(db, user)
  }
  let assert Ok(_) =
    storage.rows(
      db,
      "delete from accounts where id=$1",
      [pog.text(user)],
      decode.success(Nil),
    )
}

fn check_restart(db: pog.Connection, user: String) {
  let assert Ok(id) = boards.create(db, user, auth.token(), "Before failure")
  let cmd = [
    #("key", auth.token()),
    #("action", "board.rename"),
    #("title", "Durable change"),
    #("version", "1"),
  ]
  let assert Ok(2) = boards.command(db, user, id, cmd)
  let assert Error(storage.Unavailable) =
    rooms.run(id, fn() -> Result(Int, storage.Failure) {
      panic as "integration fixture failure"
    })
  let assert Ok(2) = boards.command(db, user, id, cmd)
  let assert Ok(title) =
    storage.scalar(db, "select title from boards where id=$1", [pog.text(id)])
  let assert "Durable change" = title
  let assert Ok(3) =
    boards.command(db, user, id, [
      #("key", auth.token()),
      #("action", "lane.create"),
      #("title", "After restart"),
      #("version", "2"),
    ])
  let assert Ok(_) =
    storage.rows(
      db,
      "delete from boards where id=$1",
      [pog.text(id)],
      decode.success(Nil),
    )
  io.println(
    "Restarted board coordinator recovered the committed version and deduplicated the retry.",
  )
}

fn measure_room(db: pog.Connection, user: String, active: Int, archived: Int) {
  let assert Ok(id) = boards.create(db, user, auth.token(), "Room memory")
  let assert Ok(_) =
    pog.query(
      "insert into tasks(board_id,lane_id,title,priority,position,archived_at)
     select l.board_id,l.id,'Task '||n,'medium',n,case when n >= $2 then now() end
     from lanes l cross join generate_series(0,$2::integer+$3::integer-1) n where l.board_id=$1 and l.position=0",
    )
    |> pog.parameter(pog.text(id))
    |> pog.parameter(pog.int(active))
    |> pog.parameter(pog.int(archived))
    |> pog.timeout(120_000)
    |> pog.execute(db)
  let assert Ok(1) = rooms.join(id, user)
  let assert Ok(2) =
    boards.command(db, user, id, [
      #("key", auth.token()),
      #("action", "board.rename"),
      #("version", "1"),
      #("title", "Room memory sample"),
    ])
  io.println(
    "active="
    <> int.to_string(active)
    <> " archived="
    <> int.to_string(archived)
    <> " coordinator_bytes="
    <> int.to_string(memory(id)),
  )
  let assert Ok(_) =
    pog.query("delete from boards where id=$1")
    |> pog.parameter(pog.text(id))
    |> pog.timeout(120_000)
    |> pog.execute(db)
  Nil
}
