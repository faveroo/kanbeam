import gleam/dynamic/decode
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import kanbeam/auth
import kanbeam/boards
import kanbeam/github_account
import kanbeam/github_webhook
import kanbeam/github_worker
import kanbeam/storage
import kanbeam/ui/account
import kanbeam/ui/snapshot
import kanbeam/ui/workspace
import pog
import wisp

pub fn cookie(req: request.Request(a)) {
  req
  |> request.get_cookies
  |> list.key_find("kanbeam_session")
  |> result.unwrap("")
}

pub fn trusted_origin(req: request.Request(a), origin: String) {
  request.get_header(req, "origin") == Ok(origin)
}

pub fn error(reason: storage.Failure) {
  let #(code, message) = error_detail(reason)
  wisp.json_response(
    json.to_string(json.object([#("error", json.string(message))])),
    code,
  )
}

fn error_detail(reason: storage.Failure) {
  case reason {
    storage.Missing -> #(404, "Quadro ou item indisponível.")
    storage.Denied -> #(403, "Você não tem permissão para esta alteração.")
    storage.Unauthorized -> #(
      401,
      "Confira suas credenciais ou entre novamente.",
    )
    storage.Invalid -> #(
      422,
      "Confira os campos, os limites e se a coluna está vazia antes de excluí-la.",
    )
    storage.Stale -> #(
      409,
      "O quadro mudou. Revise a versão atual antes de tentar novamente.",
    )
    storage.Limited -> #(
      429,
      "Muitas tentativas. Aguarde antes de tentar novamente.",
    )
    storage.Unavailable -> #(
      503,
      "Serviço temporariamente indisponível. Tente novamente.",
    )
  }
}

fn page_output(
  value: Result(a, storage.Failure),
  render: fn(a) -> wisp.Response,
) {
  case value {
    Ok(data) -> render(data)
    Error(storage.Unauthorized) ->
      wisp.html_response(account.page("login"), 401)
    Error(reason) -> {
      let #(code, message) = error_detail(reason)
      wisp.html_response(account.unavailable(message), code)
    }
  }
}

fn output(value: Result(a, storage.Failure), encode: fn(a) -> wisp.Response) {
  case value {
    Ok(data) -> encode(data)
    Error(e) -> error(e)
  }
}

fn value(key: String, data: String) {
  wisp.json_response(
    json.to_string(json.object([#(key, json.string(data))])),
    200,
  )
}

fn session_cookie(
  reply: wisp.Response,
  origin: String,
  token: String,
  max_age: String,
) {
  let secure = case string.starts_with(origin, "https://") {
    True -> "; Secure"
    False -> ""
  }
  response.set_header(
    reply,
    "set-cookie",
    "kanbeam_session="
      <> token
      <> "; Max-Age="
      <> max_age
      <> "; Path=/; HttpOnly; SameSite=Strict"
      <> secure,
  )
}

fn api_post(
  req: wisp.Request,
  db: pog.Connection,
  origin: String,
  peer: String,
  path: List(String),
  fields: boards.Fields,
) {
  let f = boards.field(fields, _)
  case path {
    ["api", "auth", action]
      if action == "register" || action == "recover" || action == "login"
    -> {
      use _ <- output(auth.allow(db, "peer:" <> peer, 60))
      case action {
        "register" ->
          output(auth.register(db, f("email"), f("name"), f("password")), value(
            "recovery",
            _,
          ))
        "recover" ->
          output(auth.recover(db, f("email"), f("code"), f("password")), value(
            "recovery",
            _,
          ))
        _ -> {
          use token <- output(auth.login(db, f("email"), f("password")))
          value("next", "/") |> session_cookie(origin, token, "1209600")
        }
      }
    }
    _ -> {
      use user <- output(auth.current(db, cookie(req)))
      case path {
        ["api", "logout"] -> {
          use _ <- output(auth.logout(db, cookie(req)))
          value("next", "/") |> session_cookie(origin, "", "0")
        }
        ["api", "profile"] -> {
          use _ <- output(
            storage.scalar(
              db,
              "update accounts set name=$2 where id=$1 returning id",
              [pog.text(user.id), pog.text(string.trim(f("name")))],
            ),
          )
          value("next", "/")
        }
        ["api", "profile", "github"] -> {
          use _ <- output(auth.allow(db, "github-setup:" <> user.id, 20))
          github_account.change(db, user.id, fields)
        }
        ["api", "notifications", id, "read"] -> {
          use _ <- output(boards.read_notification(db, user.id, id))
          value("status", "ok")
        }
        ["api", "boards"] -> {
          use id <- output(boards.create(db, user.id, f("key"), f("title")))
          value("next", "/b/" <> id)
        }
        ["api", "boards", id] -> {
          use _ <- output(auth.allow(db, "board:" <> user.id, 1200))
          use version <- output(boards.command(db, user.id, id, fields))
          wisp.json_response(
            json.to_string(json.object([#("version", json.int(version))])),
            200,
          )
        }
        _ -> error(storage.Missing)
      }
    }
  }
}

pub fn handle(
  req: wisp.Request,
  db: pog.Connection,
  origin: String,
  peer: String,
) {
  let res = route(req, db, origin, peer)
  case res.status {
    503 -> wisp.log_warning("Request temporarily unavailable")
    _ -> Nil
  }
  res
  |> response.set_header("cache-control", "no-store")
  |> response.set_header("x-content-type-options", "nosniff")
  |> response.set_header("referrer-policy", "same-origin")
  |> response.set_header(
    "content-security-policy",
    "default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self'; object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'",
  )
}

fn route(req: wisp.Request, db: pog.Connection, origin: String, peer: String) {
  let path = request.path_segments(req)
  use <- wisp.serve_static(req, under: "/assets/", from: "public")
  case req.method, path {
    http.Get, ["account", mode]
      if mode == "login" || mode == "register" || mode == "recover"
    -> wisp.html_response(account.page(mode), 200)
    http.Get, [] ->
      case auth.current(db, cookie(req)) {
        Error(storage.Unauthorized) ->
          wisp.html_response(account.page("login"), 200)
        Error(e) -> {
          let #(code, message) = error_detail(e)
          wisp.html_response(account.unavailable(message), code)
        }
        Ok(user) -> {
          use items <- page_output(boards.list_for(db, user.id))
          wisp.html_response(workspace.page(user, items, option.None), 200)
        }
      }
    http.Get, ["b", id] -> {
      use user <- page_output(auth.current(db, cookie(req)))
      use raw <- page_output(boards.snapshot(
        db,
        user.id,
        id,
        wisp.get_query(req),
      ))
      use board <- page_output(snapshot.parse(raw))
      use items <- page_output(boards.list_for(db, user.id))
      wisp.html_response(workspace.page(user, items, option.Some(board)), 200)
    }
    http.Get, [section]
      if section == "minhas-tarefas" || section == "notificacoes"
    -> {
      use user <- page_output(auth.current(db, cookie(req)))
      use items <- page_output(boards.list_for(db, user.id))
      wisp.html_response(workspace.hub(user, items, section), 200)
    }
    http.Get, ["health"] -> {
      use _ <- output(storage.one(
        db,
        "select name from schema_migrations where name='016_task_workspace.sql'",
        [],
        decode.at([0], decode.string),
      ))
      value("status", "ok")
    }
    http.Post, ["webhooks", "github"] -> github_webhook.receive(req, db)
    http.Post, ["webhooks", "github", account] ->
      github_webhook.receive_personal(req, db, account)
    http.Get, ["api", "profile", "github"] -> {
      use user <- output(auth.current(db, cookie(req)))
      output(github_account.settings(db, user.id, origin), wisp.json_response(
        _,
        200,
      ))
    }
    http.Get, ["api", "boards", id] -> {
      use user <- output(auth.current(db, cookie(req)))
      output(
        boards.snapshot(db, user.id, id, wisp.get_query(req)),
        wisp.json_response(_, 200),
      )
    }
    http.Get, ["api", "boards", id, "lanes", lane] -> {
      use user <- output(auth.current(db, cookie(req)))
      output(
        boards.lane_page(db, user.id, id, lane, wisp.get_query(req)),
        wisp.json_response(_, 200),
      )
    }
    http.Get, ["api", "boards", id, "tasks", item] -> {
      use user <- output(auth.current(db, cookie(req)))
      output(
        boards.task(db, user.id, id, item, wisp.get_query(req)),
        wisp.json_response(_, 200),
      )
    }
    http.Get, ["api", "tasks", "mine"] -> {
      use user <- output(auth.current(db, cookie(req)))
      output(
        boards.my_tasks(db, user.id, wisp.get_query(req)),
        wisp.json_response(_, 200),
      )
    }
    http.Get, ["api", "notifications"] -> {
      use user <- output(auth.current(db, cookie(req)))
      output(
        boards.notifications(db, user.id, wisp.get_query(req)),
        wisp.json_response(_, 200),
      )
    }
    http.Get, ["api", "boards", id, "archive"] -> {
      use user <- output(auth.current(db, cookie(req)))
      output(
        boards.archive_page(db, user.id, id, wisp.get_query(req)),
        wisp.json_response(_, 200),
      )
    }
    http.Get, ["api", "boards", id, "github"] -> {
      use user <- output(auth.current(db, cookie(req)))
      output(
        storage.scalar(
          db,
          "select (github_board_settings($1,$2)::jsonb || jsonb_build_object('configured',$3::boolean))::text where exists (
            select from members where account_id=$1 and board_id=$2 and role='owner')",
          [
            pog.text(user.id),
            pog.text(id),
            pog.bool(github_worker.configured()),
          ],
        ),
        wisp.json_response(_, 200),
      )
    }
    http.Post, ["api", ..] ->
      case trusted_origin(req, origin) {
        False ->
          error(storage.Denied) |> response.set_header("connection", "close")
        True -> {
          use <- wisp.require_content_type(
            req,
            "application/x-www-form-urlencoded",
          )
          use data <- wisp.require_form(wisp.set_max_body_size(req, 65_536))
          api_post(req, db, origin, peer, path, data.values)
        }
      }
    _, _ -> error(storage.Missing)
  }
}
