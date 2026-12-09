import gleam/dynamic/decode
import gleam/list
import gleam/result
import pog

pub type Failure {
  Missing
  Denied
  Stale
  Invalid
  Unavailable
  Limited
  Unauthorized
}

fn translate(error: pog.QueryError) -> Failure {
  case error {
    pog.PostgresqlError("KB404", ..) -> Missing
    pog.PostgresqlError("KB403", ..) -> Denied
    pog.PostgresqlError("KB409", ..) -> Stale
    pog.PostgresqlError("KB422", ..)
    | pog.PostgresqlError("22P02", ..)
    | pog.PostgresqlError("22007", ..)
    | pog.PostgresqlError("22008", ..)
    | pog.PostgresqlError("22003", ..)
    | pog.PostgresqlError("23502", ..)
    | pog.ConstraintViolated(..) -> Invalid
    _ -> Unavailable
  }
}

pub fn rows(
  db: pog.Connection,
  sql: String,
  params: List(pog.Value),
  row: decode.Decoder(a),
) -> Result(List(a), Failure) {
  list.fold(params, pog.query(sql), pog.parameter)
  |> pog.returning(row)
  |> pog.execute(db)
  |> result.map(fn(data) { data.rows })
  |> result.map_error(translate)
}

pub fn one(
  db: pog.Connection,
  sql: String,
  params: List(pog.Value),
  row: decode.Decoder(a),
) -> Result(a, Failure) {
  use values <- result.try(rows(db, sql, params, row))
  list.first(values) |> result.replace_error(Missing)
}

pub fn scalar(
  db: pog.Connection,
  sql: String,
  params: List(pog.Value),
) -> Result(String, Failure) {
  one(db, sql, params, decode.at([0], decode.string))
}
