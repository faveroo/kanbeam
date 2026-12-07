//// Run against a migrated test database with gleam run -m persisted_room_probe.

import envoy
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/io
import kanbeam/auth
import kanbeam/beam/rooms
import kanbeam/boards
import kanbeam/storage
import pog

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
  let assert Ok(_) =
    storage.rows(
      db,
      "delete from accounts where id=$1",
      [pog.text(user)],
      decode.success(Nil),
    )
  io.println(
    "Restarted board coordinator recovered the committed version and deduplicated the retry.",
  )
}
