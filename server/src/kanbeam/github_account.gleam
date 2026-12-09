import envoy
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/result
import gleam/string
import kanbeam/boards
import kanbeam/storage
import pog
import wisp

type ApiError =
  #(Int, Int)

@external(erlang, "kanbeam_github", "personal_enabled")
pub fn enabled() -> Bool

@external(erlang, "kanbeam_github", "set_up")
fn set_up(
  app: String,
  installation: Int,
  pem: String,
  secret: String,
  repository: String,
) -> Result(#(Int, String, String), ApiError)

@external(erlang, "kanbeam_github", "authorize")
fn authorize(
  installation: Int,
  credential: String,
  repository: String,
) -> Result(#(Int, String), ApiError)

pub fn connection(db: pog.Connection, account: String) {
  let decoder = {
    use id <- decode.field(0, decode.int)
    use credential <- decode.field(1, decode.string)
    decode.success(#(id, credential))
  }
  storage.one(
    db,
    "select id,credential from github_installations where account_id=$1",
    [pog.text(account)],
    decoder,
  )
}

pub fn settings(db: pog.Connection, account: String, origin: String) {
  let base = case envoy.get("GITHUB_WEBHOOK_BASE_URL") {
    Ok(url) if url != "" -> url
    _ -> origin
  }
  storage.scalar(
    db,
    "select jsonb_build_object('enabled',$2::boolean,'webhook',$3::text,
      'installation',i.id::text,'repositories',coalesce((select jsonb_agg(r.display_name order by r.display_name)
        from github_repository_grants g join github_repositories r using (installation_id,repository_id)
        where g.installation_id=i.id and g.account_id=a.id),'[]'))::text
     from accounts a left join github_installations i on i.account_id=a.id where a.id=$1",
    [
      pog.text(account),
      pog.bool(enabled()),
      pog.text(
        string.drop_end(base, case string.ends_with(base, "/") {
          True -> 1
          False -> 0
        })
        <> "/webhooks/github/"
        <> account,
      ),
    ],
  )
}

pub fn change(db: pog.Connection, account: String, fields: boards.Fields) {
  let f = boards.field(fields, _)
  let stored = connection(db, account)
  let command = f("operation")
  let result = case command, enabled(), stored {
    "remove", _, Ok(#(installation, _)) ->
      storage.scalar(db, "select github_remove_personal_app($1,$2::bigint)", [
        pog.text(account),
        pog.int(installation),
      ])
      |> result.map_error(fn(error) { database_error(error, True) })
    _, _, Error(error) if error != storage.Missing ->
      Error(database_error(error, False))
    _, False, _ ->
      Error(#(503, "GitHub pessoal indisponível nesta implantação."))
    "save", True, _ -> {
      let name = string.trim(f("repository"))
      case int.parse(string.trim(f("installation"))), stored {
        Ok(installation), Ok(#(existing, _)) if installation != existing ->
          Error(#(409, "Remova o App atual antes de vincular outra instalação."))
        Ok(installation), _ -> {
          let previous = case stored {
            Ok(#(_, credential)) -> credential
            Error(_) -> ""
          }
          set_up(
            string.trim(f("app")),
            installation,
            f("pem"),
            f("secret"),
            name,
          )
          |> result.map_error(api_error)
          |> result.try(fn(verified) {
            let #(repository, name, credential) = verified
            save(
              db,
              account,
              installation,
              previous,
              credential,
              repository,
              name,
            )
          })
        }
        Error(_), _ -> Error(#(422, "Informe o ID numérico da instalação."))
      }
    }
    "add", True, Ok(#(installation, credential)) ->
      authorize(installation, credential, string.trim(f("repository")))
      |> result.map_error(api_error)
      |> result.try(fn(verified) {
        let #(repository, name) = verified
        save(db, account, installation, credential, "", repository, name)
      })
    _, _, _ -> Error(#(422, "Confira a operação e a instalação do App."))
  }
  case result {
    Ok(_) -> wisp.json_response("{}", 200)
    Error(#(status, message)) ->
      wisp.json_response(
        json.to_string(json.object([#("error", json.string(message))])),
        status,
      )
  }
}

fn save(db, account, installation, previous, credential, repository, name) {
  storage.scalar(
    db,
    "select github_authorize_repository($1,$2::bigint,$3,$4,$5::bigint,$6)",
    [
      pog.text(account),
      pog.int(installation),
      pog.text(previous),
      pog.text(credential),
      pog.int(repository),
      pog.text(name),
    ],
  )
  |> result.map_error(fn(error) { database_error(error, False) })
}

fn api_error(error: ApiError) {
  case error {
    #(code, wait) if code == 429 || wait > 0 -> #(
      429,
      "O GitHub limitou as chamadas. Tente novamente mais tarde.",
    )
    #(451, _) -> #(
      422,
      "Escolha um repositório público com Issues habilitadas.",
    )
    #(code, _) if code >= 500 -> #(
      503,
      "Falha temporária ao verificar o GitHub.",
    )
    _ -> #(
      422,
      "Confira os dados do App, o repositório e a permissão de escrita em Issues.",
    )
  }
}

fn database_error(error: storage.Failure, removing: Bool) {
  case error, removing {
    storage.Stale, True -> #(
      409,
      "Desconecte os quadros que usam este App antes de removê-lo.",
    )
    storage.Stale, False -> #(
      409,
      "Esta instalação já está vinculada ou a configuração mudou. Reabra o painel.",
    )
    storage.Missing, _ -> #(404, "Instalação indisponível.")
    _, _ -> #(503, "Falha temporária ao salvar a integração.")
  }
}
