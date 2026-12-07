import gleam/dynamic/decode
import gleam/result
import gleam/string
import kanbeam/storage.{type Failure}
import pog

@external(erlang, "kanbeam_crypto", "token")
pub fn token() -> String

@external(erlang, "kanbeam_crypto", "digest")
pub fn digest(value: String) -> String

@external(erlang, "kanbeam_crypto", "hash_password")
fn hash_password(password: String) -> String

@external(erlang, "kanbeam_crypto", "verify")
fn verify(password: String, stored: String) -> Bool

pub type User {
  User(id: String, name: String, email: String)
}

pub fn current(db: pog.Connection, cookie: String) -> Result(User, Failure) {
  let row = {
    use id <- decode.field(0, decode.string)
    use name <- decode.field(1, decode.string)
    use email <- decode.field(2, decode.string)
    decode.success(User(id, name, email))
  }
  case cookie {
    "" -> Error(storage.Unauthorized)
    _ ->
      storage.one(
        db,
        "select a.id,a.name,a.email from sessions s join accounts a on a.id=s.account_id where s.token_hash=$1 and s.expires_at>now() and s.credential_version=a.credential_version",
        [pog.text(digest(cookie))],
        row,
      )
      |> result.map_error(fn(e) {
        case e {
          storage.Missing -> storage.Unauthorized
          other -> other
        }
      })
  }
}

pub fn allow(
  db: pog.Connection,
  bucket: String,
  limit: Int,
) -> Result(Nil, Failure) {
  use _ <- result.try(
    storage.scalar(
      db,
      "insert into login_limits values ($1,1,now()+interval '10 minutes')
    on conflict(bucket) do update set attempts=case when login_limits.until_at<=now() then 1 else login_limits.attempts+1 end,
    until_at=case when login_limits.until_at<=now() then excluded.until_at else login_limits.until_at end
    where login_limits.attempts<$2 or login_limits.until_at<=now() returning bucket",
      [pog.text(digest(bucket)), pog.int(limit)],
    )
    |> result.map_error(fn(e) {
      case e {
        storage.Missing -> storage.Limited
        other -> other
      }
    }),
  )
  Ok(Nil)
}

pub fn email_address(value: String) -> Result(String, Failure) {
  let email = string.lowercase(string.trim(value))
  case string.split(email, "@") {
    [local, domain] if local != "" && domain != "" ->
      case
        string.byte_size(email) <= 254
        && !string.contains(email, " ")
        && string.contains(domain, ".")
      {
        True -> Ok(email)
        False -> Error(storage.Invalid)
      }
    _ -> Error(storage.Invalid)
  }
}

fn password_ok(password: String) -> Bool {
  string.length(password) >= 12 && string.byte_size(password) <= 256
}

pub fn register(
  db: pog.Connection,
  email: String,
  name: String,
  password: String,
) -> Result(String, Failure) {
  use email <- result.try(email_address(email))
  use _ <- result.try(allow(db, "register:" <> email, 5))
  case
    password_ok(password)
    && string.length(string.trim(name)) > 0
    && string.length(name) <= 80
  {
    False -> Error(storage.Invalid)
    True -> {
      let recovery = token()
      use _ <- result.try(
        storage.scalar(
          db,
          "insert into accounts(email,name,password_hash,recovery_hash) values ($1,$2,$3,$4) returning id",
          [
            pog.text(email),
            pog.text(string.trim(name)),
            pog.text(hash_password(password)),
            pog.text(digest(recovery)),
          ],
        ),
      )
      Ok(recovery)
    }
  }
}

pub fn login(
  db: pog.Connection,
  email: String,
  password: String,
) -> Result(String, Failure) {
  use email <- result.try(email_address(email))
  use _ <- result.try(allow(db, "login:" <> email, 12))
  let stored =
    storage.scalar(
      db,
      "select coalesce((select password_hash from accounts where email=$1),'')",
      [pog.text(email)],
    )
  use stored <- result.try(stored)
  case string.byte_size(password) <= 256 && verify(password, stored) {
    False -> Error(storage.Unauthorized)
    True -> {
      let session = token()
      use _ <- result.try(
        storage.scalar(
          db,
          "insert into sessions(token_hash,account_id,credential_version) select $1,id,credential_version from accounts where email=$2 and password_hash=$3 returning token_hash",
          [pog.text(digest(session)), pog.text(email), pog.text(stored)],
        ),
      )
      Ok(session)
    }
  }
}

pub fn recover(
  db: pog.Connection,
  email: String,
  code: String,
  password: String,
) -> Result(String, Failure) {
  use email <- result.try(email_address(email))
  use _ <- result.try(allow(db, "recover:" <> email, 5))
  case password_ok(password) && string.byte_size(code) == 64 {
    False -> Error(storage.Invalid)
    True -> {
      let replacement = token()
      use _ <- result.try(
        storage.scalar(
          db,
          "with changed as (
        update accounts set password_hash=$3,recovery_hash=$4,credential_version=credential_version+1 where email=$1 and recovery_hash=$2 returning id
      ), revoked as (delete from sessions using changed where account_id=changed.id)
      select id from changed",
          [
            pog.text(email),
            pog.text(digest(code)),
            pog.text(hash_password(password)),
            pog.text(digest(replacement)),
          ],
        )
        |> result.map_error(fn(e) {
          case e {
            storage.Missing -> storage.Unauthorized
            other -> other
          }
        }),
      )
      Ok(replacement)
    }
  }
}

pub fn logout(db: pog.Connection, session: String) {
  storage.rows(
    db,
    "delete from sessions where token_hash=$1",
    [pog.text(digest(session))],
    decode.success(Nil),
  )
}
