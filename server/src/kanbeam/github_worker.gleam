import envoy
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import gleam/uri
import kanbeam/beam/rooms
import kanbeam/github_account
import kanbeam/storage
import pog
import wisp

type ApiError =
  #(Int, Int)

type Job {
  Job(
    id: Int,
    lease: String,
    kind: String,
    item: String,
    installation: Int,
    repository: Int,
    credential: String,
    mode: String,
    page: Int,
    since: Option(String),
    issue_updated_at: Int,
  )
}

@external(erlang, "kanbeam_github", "repository")
fn repository(
  installation: Int,
  repository: Int,
  credential: String,
) -> Result(String, ApiError)

@external(erlang, "kanbeam_github", "api")
fn api(
  method: String,
  installation: Int,
  repository: Int,
  credential: String,
  owner_name: String,
  endpoint: String,
  body: String,
) -> Result(#(String, Bool), ApiError)

@external(erlang, "kanbeam_github", "issue")
fn issue(raw: String, minimum: Int) -> Result(String, Int)

@external(erlang, "kanbeam_github", "confirm_issue")
fn confirm_issue(
  public: String,
  written: String,
  id: Int,
) -> Result(String, Int)

@external(erlang, "kanbeam_github", "issue_page")
fn issue_page(raw: String) -> Result(List(String), Nil)

@external(erlang, "kanbeam_github", "label_page")
fn label_page(raw: String) -> Result(List(#(Int, String)), Nil)

@external(erlang, "kanbeam_github", "push_changes")
fn push_changes(
  context: String,
  issue: String,
) -> Result(#(String, String, List(#(String, String))), Nil)

@external(erlang, "kanbeam_github", "create_payload")
fn create_payload(context: String, marker: String) -> String

@external(erlang, "kanbeam_github", "issue_number")
fn issue_number(raw: String) -> Result(Int, Nil)

@external(erlang, "kanbeam_github", "find_created")
fn find_created(raw: String, marker: String) -> Result(Int, Nil)

pub fn configured() -> Bool {
  github_account.enabled() || shared_app_configured()
}

fn shared_app_configured() -> Bool {
  case
    envoy.get("GITHUB_APP_ID"),
    envoy.get("GITHUB_APP_KEY_FILE"),
    envoy.get("GITHUB_WEBHOOK_SECRET")
  {
    Ok(id), Ok(path), Ok(secret) -> id != "" && path != "" && secret != ""
    _, _, _ -> False
  }
}

pub fn start(db: pog.Connection) {
  actor.new_with_initialiser(1000, fn(subject) {
    let enabled = configured()
    case enabled {
      True -> {
        let _ = process.send_after(subject, 1000, Nil)
        Nil
      }
      False -> Nil
    }
    Ok(actor.initialised(#(subject, 0)) |> actor.returning(subject))
  })
  |> actor.on_message(fn(state, _) {
    let #(subject, tick) = state
    case tick % 30 {
      0 -> {
        let _ = database(db, "select github_schedule()::text", [])
        Nil
      }
      _ -> Nil
    }
    case
      storage.scalar(
        db,
        "with claimed as materialized (select github_claim()::jsonb as job)
        select (job || jsonb_build_object('credential',coalesce(i.credential,'')))::text
        from claimed join github_installations i on i.id=(job->>'installation')::bigint",
        [],
      )
    {
      Error(storage.Missing) -> Nil
      Error(_) -> wisp.log_warning("GitHub queue will retry")
      Ok(raw) ->
        case json.parse(raw, job_decoder()) {
          Ok(job) -> process_job(db, job)
          Error(_) -> wisp.log_warning("GitHub queue could not decode a job")
        }
    }
    let _ = process.send_after(subject, 1000, Nil)
    actor.continue(#(subject, { tick + 1 } % 30))
  })
  |> actor.start()
}

fn job_decoder() {
  let data = {
    use mode <- decode.optional_field("mode", "", decode.string)
    use page <- decode.optional_field("page", 1, decode.int)
    use since <- decode.optional_field(
      "since",
      None,
      decode.optional(decode.string),
    )
    use updated <- decode.optional_field(
      "issue_updated_at",
      None,
      decode.optional(decode.int),
    )
    decode.success(#(mode, page, since, option.unwrap(updated, 0)))
  }
  use id <- decode.field("id", decode.int)
  use lease <- decode.field("lease_token", decode.string)
  use kind <- decode.field("kind", decode.string)
  use item <- decode.field("item", decode.string)
  use installation <- decode.field("installation", decode.int)
  use repository <- decode.field("repository", decode.int)
  use credential <- decode.field("credential", decode.string)
  use params <- decode.field("data", data)
  decode.success(Job(
    id,
    lease,
    kind,
    item,
    installation,
    repository,
    credential,
    params.0,
    params.1,
    params.2,
    params.3,
  ))
}

fn database(db: pog.Connection, sql: String, params: List(pog.Value)) {
  storage.rows(db, sql, params, decode.success(Nil))
  |> result.map(fn(_) { Nil })
  |> result.replace_error(#(503, 0))
}

fn job_params(job: Job) {
  [pog.int(job.id), pog.text(job.lease)]
}

fn signal(value: Result(String, storage.Failure)) {
  case value {
    Ok("") -> Ok(Nil)
    Ok(board) -> Ok(rooms.changed(board))
    Error(_) -> Error(#(503, 0))
  }
}

fn save_result(db: pog.Connection, job: Job, value: Result(Nil, ApiError)) {
  let #(state, error, wait) = case value {
    Ok(_) -> #("done", "", 0)
    Error(#(425, 0)) -> #(
      "retry",
      "A API do GitHub ainda retornou uma versão anterior da issue.",
      0,
    )
    Error(#(code, retry)) -> {
      let status = case code, retry {
        451, _ -> "blocked"
        400, 0 | 404, 0 | 409, 0 | 422, 0 | 460, 0 -> "failed"
        _, _ -> "retry"
      }
      #(status, "GitHub HTTP/status " <> int.to_string(code), retry)
    }
  }
  let outcome =
    storage.scalar(
      db,
      "select github_job_result($1::bigint,$2,$3,$4,$5)",
      list.append(job_params(job), [
        pog.text(state),
        pog.text(error),
        pog.int(wait),
      ]),
    )
  case signal(outcome) {
    Ok(_) -> Nil
    Error(_) -> wisp.log_warning("GitHub queue could not commit a job result")
  }
}

fn process_job(db: pog.Connection, job: Job) {
  let result = case
    repository(job.installation, job.repository, job.credential)
  {
    Error(#(code, 0)) if code == 403 || code == 404 || code == 422 ->
      Error(#(451, 0))
    Error(error) -> Error(error)
    Ok(name) ->
      case
        storage.scalar(
          db,
          "select name from github_public_name($1::bigint,$2,$3) as name where name is not null",
          list.append(job_params(job), [pog.text(name)]),
        )
      {
        Error(storage.Missing) -> Ok(Nil)
        Error(_) -> Error(#(503, 0))
        Ok(_) -> run(db, job, name)
      }
  }
  save_result(db, job, result)
}

fn github(
  job: Job,
  name: String,
  method: String,
  endpoint: String,
  payload: String,
) {
  api(
    method,
    job.installation,
    job.repository,
    job.credential,
    name,
    endpoint,
    payload,
  )
}

fn run(db: pog.Connection, job: Job, name: String) -> Result(Nil, ApiError) {
  case job.kind {
    "verify" -> Ok(Nil)
    "issue" ->
      case read_issue(job, name, job.item) {
        Error(#(404, 0)) -> Ok(Nil)
        Error(error) -> Error(error)
        Ok(payload) -> apply_issue(db, job, payload, "issue")
      }
    "scan" -> scan(db, job, name)
    "label" -> synchronize_label(db, job, name, 1)
    "push" -> push(db, job, name)
    "create" -> create(db, job, name)
    _ -> Error(#(422, 0))
  }
}

fn read_issue(job: Job, name: String, number: String) {
  use response <- result.try(github(job, name, "GET", "/issues/" <> number, ""))
  issue(response.0, job.issue_updated_at)
  |> result.map_error(fn(code) { #(code, 0) })
}

fn apply_issue(db: pog.Connection, job: Job, payload: String, mode: String) {
  storage.scalar(
    db,
    "select github_apply_issue($1::bigint,$2,$3::text::jsonb,$4)",
    list.append(job_params(job), [pog.text(payload), pog.text(mode)]),
  )
  |> signal
}

fn scan_path(page: Int, since: Option(String)) {
  let root = "/issues?state=all&per_page=25&page=" <> int.to_string(page)
  case since {
    None -> root <> "&sort=created&direction=asc"
    Some(date) ->
      root <> "&sort=updated&direction=asc&since=" <> uri.percent_encode(date)
  }
}

fn scan(db: pog.Connection, job: Job, name: String) {
  let path = case job.mode {
    "preview" -> "/issues?state=all&per_page=25&sort=updated&direction=desc"
    _ -> scan_path(job.page, job.since)
  }
  use response <- result.try(github(job, name, "GET", path, ""))
  use issues <- result.try(
    issue_page(response.0) |> result.replace_error(#(502, 0)),
  )
  case job.mode {
    "preview" ->
      storage.scalar(
        db,
        "select github_save_triage_preview($1::bigint,$2,$3::text::jsonb)",
        list.append(job_params(job), [
          pog.text("[" <> string.join(issues, ",") <> "]"),
        ]),
      )
      |> signal
    _ -> apply_scan(db, job, issues, response.1)
  }
}

fn apply_scan(db: pog.Connection, job: Job, issues: List(String), more: Bool) {
  use _ <- result.try(
    list.try_each(issues, fn(payload) {
      apply_issue(db, job, payload, job.mode)
    }),
  )
  database(
    db,
    "select github_scan_advance($1::bigint,$2,$3)",
    list.append(job_params(job), [pog.bool(more)]),
  )
}

fn synchronize_label(
  db: pog.Connection,
  job: Job,
  name: String,
  page: Int,
) -> Result(Nil, ApiError) {
  let endpoint = "/labels?per_page=100&page=" <> int.to_string(page)
  use response <- result.try(github(job, name, "GET", endpoint, ""))
  use labels <- result.try(
    label_page(response.0) |> result.replace_error(#(502, 0)),
  )
  use target <- result.try(
    int.parse(job.item) |> result.replace_error(#(422, 0)),
  )
  case list.key_find(labels, target), response.1 {
    Error(_), True if page < 30 -> synchronize_label(db, job, name, page + 1)
    Error(_), True -> Error(#(422, 0))
    label, _ ->
      storage.scalar(
        db,
        "select github_apply_label($1::bigint,$2,nullif($3,'')::jsonb)",
        list.append(job_params(job), [pog.text(result.unwrap(label, ""))]),
      )
      |> signal
  }
}

fn push_decoder() {
  use number <- decode.field("number", decode.int)
  use stable_id <- decode.field("issue_id", decode.int)
  decode.success(#(number, stable_id))
}

fn write(
  db: pog.Connection,
  job: Job,
  name: String,
  method: String,
  endpoint: String,
  payload: String,
) {
  use _ <- result.try(
    storage.scalar(
      db,
      "select i.id from integration_outbox j
       join board_integrations i on i.id=j.integration_id and i.status='active'
       join members m on m.board_id=i.board_id and m.account_id=i.owner_id and m.role='owner'
       join tasks t on t.board_id=j.board_id and t.id=j.item
       where j.id=$1::bigint and j.lease_token=$2 and j.state='leased'",
      job_params(job),
    )
    |> result.map_error(fn(error) {
      case error {
        storage.Missing -> #(403, 0)
        _ -> #(503, 0)
      }
    }),
  )
  github(job, name, method, endpoint, payload)
}

fn ensure_label(
  db: pog.Connection,
  job: Job,
  name: String,
  label: #(String, String),
) {
  let path = "/labels/" <> uri.percent_encode(label.0)
  case github(job, name, "GET", path, "") {
    Ok(_) -> Ok(Nil)
    Error(#(404, 0)) ->
      case write(db, job, name, "POST", "/labels", label.1) {
        Ok(_) -> Ok(Nil)
        Error(#(422, 0)) ->
          github(job, name, "GET", path, "") |> result.map(fn(_) { Nil })
        Error(error) -> Error(error)
      }
    Error(error) -> Error(error)
  }
}

fn complete_push(db, job, payload, context, reconcile) {
  storage.scalar(
    db,
    "select github_complete_push($1::bigint,$2,$3::text::jsonb,$4::text::jsonb,$5)",
    list.append(job_params(job), [
      pog.text(payload),
      pog.text(context),
      pog.bool(reconcile),
    ]),
  )
  |> signal
}

fn push(db: pog.Connection, job: Job, name: String) {
  case
    storage.scalar(
      db,
      "select payload from github_push_context($1::bigint,$2) as payload where payload is not null",
      job_params(job),
    )
  {
    Error(storage.Missing) -> Ok(Nil)
    Error(_) -> Error(#(503, 0))
    Ok(context) -> {
      use binding <- result.try(
        json.parse(context, push_decoder()) |> result.replace_error(#(422, 0)),
      )
      let number = int.to_string(binding.0)
      use remote <- result.try(read_issue(job, name, number))
      use stable_id <- result.try(
        json.parse(remote, decode.at(["id"], decode.int))
        |> result.replace_error(#(502, 0)),
      )
      case stable_id == binding.1 {
        False -> Error(#(409, 0))
        True -> {
          use update <- result.try(
            push_changes(context, remote) |> result.replace_error(#(422, 0)),
          )
          case update.0 {
            "same" | "conflict" ->
              complete_push(db, job, remote, context, update.0 == "conflict")
            _ -> {
              use _ <- result.try(
                list.try_each(update.2, ensure_label(db, job, name, _)),
              )
              let endpoint = "/issues/" <> number
              use written <- result.try(write(
                db,
                job,
                name,
                "PATCH",
                endpoint,
                update.1,
              ))
              use public <- result.try(github(job, name, "GET", endpoint, ""))
              use confirmed <- result.try(
                confirm_issue(public.0, written.0, binding.1)
                |> result.map_error(fn(code) { #(code, 0) }),
              )
              complete_push(db, job, confirmed, context, update.0 == "merge")
            }
          }
        }
      }
    }
  }
}

fn created(
  job: Job,
  name: String,
  marker: String,
  since: Option(String),
  page: Int,
) -> Result(Int, ApiError) {
  use response <- result.try(github(
    job,
    name,
    "GET",
    scan_path(page, since),
    "",
  ))
  case find_created(response.0, marker), response.1 {
    Ok(number), _ -> Ok(number)
    Error(_), True if page < 20 -> created(job, name, marker, since, page + 1)
    _, _ -> Error(#(460, 0))
  }
}

fn confirm_create(db: pog.Connection, job: Job, name: String, number: Int) {
  use payload <- result.try(read_issue(job, name, int.to_string(number)))
  apply_issue(db, job, payload, "create_ack")
}

fn create(db: pog.Connection, job: Job, name: String) {
  case
    storage.scalar(
      db,
      "select payload from github_create_context($1::bigint,$2) as payload where payload is not null",
      job_params(job),
    )
  {
    Error(storage.Missing) -> Ok(Nil)
    Error(_) -> Error(#(503, 0))
    Ok(context) -> {
      let decoder = {
        use marker <- decode.field("marker", decode.optional(decode.string))
        use started <- decode.field("started", decode.optional(decode.string))
        decode.success(#(marker, started))
      }
      use stage <- result.try(
        json.parse(context, decoder) |> result.replace_error(#(422, 0)),
      )
      case stage {
        #(Some(marker), since) -> {
          use number <- result.try(created(job, name, marker, since, 1))
          confirm_create(db, job, name, number)
        }
        #(None, _) -> {
          use marker <- result.try(
            storage.scalar(
              db,
              "select marker from github_begin_create($1::bigint,$2) as marker where marker is not null",
              job_params(job),
            )
            |> result.replace_error(#(503, 0)),
          )
          use response <- result.try(write(
            db,
            job,
            name,
            "POST",
            "/issues",
            create_payload(context, marker),
          ))
          use number <- result.try(
            issue_number(response.0) |> result.replace_error(#(502, 0)),
          )
          confirm_create(db, job, name, number)
        }
      }
    }
  }
}
