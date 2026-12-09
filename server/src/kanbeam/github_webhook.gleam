import envoy
import gleam/http/request
import gleam/result
import kanbeam/github_account
import kanbeam/storage
import pog
import wisp

@external(erlang, "kanbeam_github", "signature")
pub fn signature(secret: String, raw: BitArray, submitted: String) -> Bool

@external(erlang, "kanbeam_github", "webhook")
pub fn event(
  kind: String,
  raw: BitArray,
) -> Result(#(String, Int, Int, Int, Int, String), Nil)

@external(erlang, "kanbeam_github", "personal_signature")
fn personal_signature(
  installation: Int,
  credential: String,
  raw: BitArray,
  submitted: String,
) -> Result(Bool, Nil)

pub fn receive(req: wisp.Request, db: pog.Connection) {
  case envoy.get("GITHUB_WEBHOOK_SECRET") {
    Ok(secret) if secret != "" ->
      verify(req, db, "", "", 0, fn(raw, submitted) {
        Ok(signature(secret, raw, submitted))
      })
    _ -> wisp.response(404)
  }
}

pub fn receive_personal(
  req: wisp.Request,
  db: pog.Connection,
  account: String,
) {
  case github_account.connection(db, account) {
    Ok(#(installation, credential)) ->
      verify(req, db, account, credential, installation, fn(raw, submitted) {
        personal_signature(installation, credential, raw, submitted)
      })
    Error(storage.Missing) -> wisp.response(404)
    Error(_) -> wisp.response(503)
  }
}

fn verify(req, db, account, credential, expected, check) {
  use <- wisp.require_content_type(req, "application/json")
  let submitted =
    request.get_header(req, "x-hub-signature-256") |> result.unwrap("")
  case wisp.read_body_bits(wisp.set_max_body_size(req, 2_097_152)) {
    Error(_) -> wisp.response(413)
    Ok(raw) ->
      case check(raw, submitted) {
        Error(_) -> wisp.response(503)
        Ok(False) -> wisp.response(401)
        Ok(True) -> persist(db, req, raw, account, credential, expected)
      }
  }
}

fn persist(
  db: pog.Connection,
  req: wisp.Request,
  raw: BitArray,
  account: String,
  credential: String,
  expected: Int,
) {
  let kind = request.get_header(req, "x-github-event") |> result.unwrap("")
  case request.get_header(req, "x-github-delivery"), event(kind, raw) {
    Error(_), _ -> wisp.response(400)
    _, Error(_) -> wisp.response(204)
    _, Ok(#(_, installation, _, _, _, _))
      if expected != 0 && installation != expected
    -> wisp.response(401)
    Ok(delivery), Ok(#(event, installation, repository, number, issue, data)) ->
      case
        storage.scalar(
          db,
          "select github_receive_scoped($1,$2,$3::bigint,$4::bigint,$5::bigint,$6::bigint,$7::text::jsonb,$8,$9)::text",
          [
            pog.text(delivery),
            pog.text(event),
            pog.int(installation),
            pog.int(repository),
            pog.int(number),
            pog.int(issue),
            pog.text(data),
            pog.text(account),
            pog.text(credential),
          ],
        )
      {
        Ok(_) -> wisp.response(202)
        Error(storage.Invalid) -> wisp.response(400)
        Error(_) -> wisp.response(503)
      }
  }
}
