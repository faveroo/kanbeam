import envoy
import gleam/http/request
import gleam/result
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

pub fn receive(req: wisp.Request, db: pog.Connection) {
  case envoy.get("GITHUB_WEBHOOK_SECRET") {
    Ok(secret) if secret != "" -> {
      use <- wisp.require_content_type(req, "application/json")
      let submitted =
        request.get_header(req, "x-hub-signature-256") |> result.unwrap("")
      case wisp.read_body_bits(wisp.set_max_body_size(req, 2_097_152)) {
        Error(_) -> wisp.response(413)
        Ok(raw) ->
          case signature(secret, raw, submitted) {
            False -> wisp.response(401)
            True -> persist(db, req, raw)
          }
      }
    }
    _ -> wisp.response(404)
  }
}

fn persist(db: pog.Connection, req: wisp.Request, raw: BitArray) {
  let kind = request.get_header(req, "x-github-event") |> result.unwrap("")
  case request.get_header(req, "x-github-delivery"), event(kind, raw) {
    Error(_), _ -> wisp.response(400)
    _, Error(_) -> wisp.response(204)
    Ok(delivery), Ok(#(event, installation, repository, number, issue, data)) ->
      case
        storage.scalar(
          db,
          "select github_receive($1,$2,$3::bigint,$4::bigint,$5::bigint,$6::bigint,$7::text::jsonb)::text",
          [
            pog.text(delivery),
            pog.text(event),
            pog.int(installation),
            pog.int(repository),
            pog.int(number),
            pog.int(issue),
            pog.text(data),
          ],
        )
      {
        Ok(_) -> wisp.response(202)
        Error(storage.Invalid) -> wisp.response(400)
        Error(_) -> wisp.response(503)
      }
  }
}
