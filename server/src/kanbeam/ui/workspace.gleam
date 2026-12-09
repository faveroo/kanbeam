import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import kanbeam/auth
import kanbeam/boards
import kanbeam/ui/components as c
import kanbeam/ui/dialogs
import kanbeam/ui/snapshot.{type Board, type Card, type Label, type Lane}
import lustre/attribute as a
import lustre/element.{none, text}
import lustre/element/html as h

fn board_links(all: List(boards.Summary), personal: Bool, current: String) {
  let items = list.filter(all, fn(b) { { b.members == 1 } == personal })
  case items {
    [] -> none()
    _ ->
      h.section([], [
        h.h2([a.class("rail-label")], [
          text(case personal {
            True -> "Pessoais"
            False -> "Compartilhados"
          }),
        ]),
        ..list.map(items, fn(b) {
          h.a(
            [
              a.href("/b/" <> b.id),
              a.class("rail-link"),
              c.attr("aria-current", case b.id == current {
                True -> "page"
                False -> "false"
              }),
            ],
            [
              h.span([a.class("mini-board"), c.attr("aria-hidden", "true")], []),
              text(b.title),
            ],
          )
        })
      ])
  }
}

fn rail(all: List(boards.Summary), current: String, user: auth.User) {
  h.aside([a.id("sidebar")], [
    c.brand(),
    h.nav([c.attr("aria-label", "Meus quadros")], [
      h.div([a.class("rail-heading")], [
        h.a([a.href("/")], [text("Meus quadros")]),
        h.button(
          [
            a.class("rail-add"),
            c.attr("data-open", "new-board"),
            c.attr("aria-label", "Criar quadro"),
          ],
          [text("+")],
        ),
      ]),
      h.a(
        [
          a.href("/minhas-tarefas"),
          a.class("rail-link"),
          c.attr("aria-current", case current {
            "minhas-tarefas" -> "page"
            _ -> "false"
          }),
        ],
        [text("Minhas tarefas")],
      ),
      h.a(
        [
          a.href("/notificacoes"),
          a.class("rail-link"),
          c.attr("aria-current", case current {
            "notificacoes" -> "page"
            _ -> "false"
          }),
        ],
        [text("Notificações")],
      ),
      board_links(all, True, current),
      board_links(all, False, current),
    ]),
    h.button([a.class("account-switch"), c.attr("data-open", "profile")], [
      h.span([a.class("avatar")], [text(initial(user.name))]),
      h.span([], [text(user.name), h.small([], [text("Meu perfil")])]),
    ]),
  ])
}

fn initial(name: String) {
  string.slice(name, 0, 1) |> string.uppercase
}

fn top() {
  h.header([a.class("topbar")], [
    h.button(
      [
        a.class("mobile-menu"),
        c.attr("data-menu", ""),
        c.attr("aria-controls", "sidebar"),
        c.attr("aria-expanded", "false"),
      ],
      [text("Quadros")],
    ),
    h.span([a.class("path")], [text("Espaço de trabalho")]),
    h.button([a.class("quiet"), c.attr("data-theme", "")], [
      text("Alternar tema"),
    ]),
  ])
}

fn count(n: Int, singular: String, plural: String) {
  int.to_string(n)
  <> " "
  <> case n {
    1 -> singular
    _ -> plural
  }
}

fn directory(items: List(boards.Summary)) {
  h.section([a.class("directory")], [
    h.div([a.class("title-row")], [
      h.h1([], [text("Meus quadros")]),
      c.button("+ Criar quadro", "new-board", "primary"),
    ]),
    case items {
      [] ->
        h.div([a.class("empty-library")], [
          h.span([a.class("folio"), c.attr("aria-hidden", "true")], [
            h.i([], []),
            h.i([], []),
            h.i([], []),
          ]),
          h.h2([], [text("Seu primeiro quadro")]),
          h.p([], [
            text(
              "Crie um quadro para organizar tarefas em colunas e trabalhar com outras pessoas.",
            ),
          ]),
        ])
      _ ->
        h.div(
          [a.class("library")],
          list.map(items, fn(item) {
            h.a([a.href("/b/" <> item.id)], [
              h.span([a.class("mini-board"), c.attr("aria-hidden", "true")], []),
              h.strong([], [text(item.title)]),
              h.small([], [
                text(count(item.members, "participante", "participantes")),
              ]),
              text("→"),
            ])
          }),
        )
    },
  ])
}

fn card_view(
  card: Card,
  people: dict.Dict(String, String),
  labels: dict.Dict(String, Label),
  editable: Bool,
) {
  let priority = case card.priority {
    "high" -> "Alta"
    "medium" -> "Média"
    _ -> "Baixa"
  }
  let #(repository, number, sync) = case card.github {
    Some(issue) -> #(
      issue.repository,
      int.to_string(issue.number),
      issue.status,
    )
    None -> #("", "", option.unwrap(card.github_request, ""))
  }
  h.button(
    [
      a.type_("button"),
      a.class("card"),
      a.id("card-" <> card.id),
      c.attr("data-card", card.id),
      c.attr("data-priority", card.priority),
      c.attr("data-assignee", card.assignee),
      c.attr("data-position", int.to_string(card.position)),
      c.attr("data-labels", string.join(card.labels, ",")),
      c.attr("data-github-repo", repository),
      c.attr("data-github-number", number),
      c.attr("data-github-status", sync),
      c.attr("draggable", case editable {
        True -> "true"
        False -> "false"
      }),
    ],
    [
      h.strong([a.class("card-title")], [text(card.title)]),
      case card.description {
        "" -> none()
        _ -> h.span([a.class("card-summary")], [text(card.description)])
      },
      h.span([a.class("card-meta")], [
        h.span([a.class("priority " <> card.priority)], [
          h.i([c.attr("aria-hidden", "true")], []),
          text(priority),
        ]),
        case dict.get(people, card.assignee) {
          Ok(name) -> h.span([a.class("person"), a.title(name)], [text(name)])
          Error(_) -> none()
        },
      ]),
      case card.labels {
        [] -> none()
        ids ->
          h.span(
            [a.class("card-labels")],
            list.filter_map(ids, fn(id) {
              case dict.get(labels, id) {
                Ok(label) ->
                  Ok(
                    h.span(
                      [
                        a.class("label-chip"),
                        a.title(label.description),
                        c.attr("data-label-color", label.color),
                      ],
                      [text(label.name)],
                    ),
                  )
                Error(_) -> Error(Nil)
              }
            }),
          )
      },
      case number {
        "" ->
          case sync {
            "pending" | "leased" ->
              h.small([a.class("github-card")], [
                text("Criação da issue pendente"),
              ])
            "failed" ->
              h.small([a.class("github-card")], [text("Falha ao criar issue")])
            _ -> none()
          }
        _ ->
          h.small([a.class("github-card")], [
            h.img([a.src("/assets/github-mark.svg"), a.alt("GitHub")]),
            text("#" <> number),
            text(case sync {
              "active" | "synced" -> ""
              "pending" -> " · Pendente"
              "paused" -> " · Pausada"
              "checking" -> " · Verificando"
              _ -> " · Falha de sincronização"
            }),
          ])
      },
      h.span([a.class("task-indicators")], [
        case card.due_date {
          Some(date) ->
            h.small(
              [
                a.class("task-indicator"),
                c.attr("data-due", date),
                c.attr("data-completed", case card.completed {
                  Some(_) -> "true"
                  None -> "false"
                }),
              ],
              [text(date)],
            )
          None -> none()
        },
        case card.blocked_reason {
          Some(reason) ->
            h.small([a.class("task-indicator attention"), a.title(reason)], [
              text("Bloqueada"),
            ])
          None -> none()
        },
        case card.stagnant {
          True ->
            h.small([a.class("task-indicator attention")], [text("Parada")])
          False -> none()
        },
        case card.checklist_total {
          0 -> none()
          n ->
            h.small([a.class("task-indicator")], [
              text(
                int.to_string(card.checklist_done)
                <> " de "
                <> int.to_string(n)
                <> " itens",
              ),
            ])
        },
      ]),
    ],
  )
}

fn card_row(card: Card, people, labels, editable: Bool) {
  h.div([a.class("card-row")], [
    card_view(card, people, labels, editable),
    case editable {
      True ->
        h.button(
          [
            a.type_("button"),
            a.class("card-move quiet"),
            c.attr("data-quick-move", card.id),
            c.attr("aria-label", "Mover tarefa " <> card.title),
          ],
          [text("Mover")],
        )
      False -> none()
    },
  ])
}

fn lane_view(
  lane: Lane,
  people: dict.Dict(String, String),
  labels: dict.Dict(String, Label),
  editable: Bool,
  index: Int,
) {
  h.section(
    [
      a.class("lane"),
      c.attr("data-lane", lane.id),
      c.attr("data-total", int.to_string(lane.total)),
      c.attr(
        "data-limit",
        option.map(lane.work_limit, int.to_string) |> option.unwrap(""),
      ),
      c.attr(
        "data-stagnant-days",
        option.map(lane.stagnant_days, int.to_string) |> option.unwrap(""),
      ),
      c.attr("data-completes", case lane.completes {
        True -> "true"
        False -> "false"
      }),
      c.attr("data-next", case lane.next {
        Some(value) -> int.to_string(value)
        None -> ""
      }),
      c.attr("aria-labelledby", "lane-" <> lane.id),
    ],
    [
      h.header([], [
        h.i(
          [
            a.class("lane-marker tone-" <> int.to_string(index % 4)),
            c.attr("aria-hidden", "true"),
          ],
          [],
        ),
        h.h2([a.id("lane-" <> lane.id)], [text(lane.title)]),
        h.span([a.class("qty")], [
          text(case lane.matched == lane.total {
            True -> int.to_string(lane.total)
            False ->
              int.to_string(lane.matched) <> " de " <> int.to_string(lane.total)
          }),
        ]),
        case lane.work_limit {
          Some(limit) ->
            h.span(
              [
                a.class(case lane.total > limit {
                  True -> "task-indicator attention"
                  False -> "task-indicator"
                }),
              ],
              [
                text(case lane.total > limit {
                  True ->
                    "Limite excedido · "
                    <> int.to_string(lane.total)
                    <> "/"
                    <> int.to_string(limit)
                  False -> "Limite " <> int.to_string(limit)
                }),
              ],
            )
          None -> none()
        },
        case editable {
          True ->
            h.button(
              [
                a.class("icon"),
                c.attr("data-open", "lane-settings"),
                c.attr("aria-label", "Opções de " <> lane.title),
              ],
              [text("···")],
            )
          False -> none()
        },
      ]),
      h.div([a.class("cards")], case lane.tasks, lane.total {
        [], n if n > 0 -> [
          h.p([a.class("muted lane-empty")], [
            text("Nenhuma tarefa corresponde aos filtros."),
          ]),
        ]
        _, _ -> list.map(lane.tasks, card_row(_, people, labels, editable))
      }),
      h.div([a.class("lane-pages")], [
        h.button(
          [
            a.type_("button"),
            a.class("quiet"),
            c.attr("data-page-back", ""),
            a.hidden(True),
          ],
          [text("Anterior")],
        ),
        h.button(
          [
            a.type_("button"),
            a.class("quiet"),
            c.attr("data-page-next", ""),
            a.hidden(lane.next == None),
          ],
          [text("Próxima página")],
        ),
      ]),
      case editable {
        True -> c.button("+ Tarefa", "task", "add-task")
        False -> none()
      },
    ],
  )
}

fn board_view(b: Board) {
  let editable = b.role != "viewer"
  let total = list.fold(b.lanes, 0, fn(n, l) { n + l.total })
  let matched = list.fold(b.lanes, 0, fn(n, l) { n + l.matched })
  let labels =
    b.labels |> list.map(fn(label) { #(label.id, label) }) |> dict.from_list
  let people =
    b.members |> list.map(fn(m) { #(m.id, m.name) }) |> dict.from_list
  h.section(
    [
      a.id("board"),
      c.attr("data-id", b.id),
      c.attr("data-version", int.to_string(b.version)),
      c.attr("data-role", b.role),
    ],
    [
      h.div([a.class("board-head")], [
        h.div([a.class("context-line")], [
          h.span([a.id("sync"), c.attr("role", "status")], [text("Conectando…")]),
        ]),
        h.div([a.class("title-row")], [
          h.h1([], [text(b.title)]),
          h.div([a.class("actions")], [
            c.button("Participantes", "members", "secondary"),
            c.button("Opções", "board-settings", "secondary"),
          ]),
        ]),
        h.div([a.class("board-bar")], [
          h.div([a.class("board-count")], [
            text(case matched == total {
              True -> count(total, "tarefa ativa", "tarefas ativas")
              False ->
                int.to_string(matched)
                <> " de "
                <> count(total, "tarefa ativa", "tarefas ativas")
            }),
          ]),
          h.div([a.class("actions")], [
            c.button("Histórico", "history", "quiet"),
            c.button(
              count(b.archived, "arquivada", "arquivadas"),
              "archive",
              "quiet",
            ),
            c.button("Filtros", "label-filter", "quiet"),
            case editable {
              True -> c.button("+ Coluna", "new-lane", "quiet")
              False -> none()
            },
          ]),
        ]),
        h.form(
          [a.id("task-search"), a.class("task-search"), c.attr("method", "get")],
          [
            h.label([], [
              h.span([a.class("visually-hidden")], [
                text("Pesquisar tarefas ativas"),
              ]),
              h.input([
                a.name("q"),
                a.type_("search"),
                c.attr("maxlength", "120"),
                c.attr("placeholder", "Pesquisar tarefas ou issues"),
              ]),
            ]),
            h.button([a.type_("submit"), a.class("secondary")], [text("Buscar")]),
            h.a(
              [
                a.class("quiet"),
                a.href("/b/" <> b.id),
                a.id("task-search-clear"),
                a.hidden(True),
              ],
              [text("Limpar busca e filtros")],
            ),
          ],
        ),
      ]),
      h.div(
        [
          a.class("lanes"),
          a.tabindex(0),
          c.attr("aria-label", "Colunas do quadro"),
        ],
        case b.lanes {
          [] -> [
            h.p([a.class("empty-columns")], [
              text("Este quadro ainda não tem colunas."),
            ]),
          ]
          _ ->
            list.index_map(b.lanes, fn(l, i) {
              lane_view(l, people, labels, editable, i)
            })
        },
      ),
      dialogs.board(b),
    ],
  )
}

pub fn page(
  user: auth.User,
  items: List(boards.Summary),
  active: Option(Board),
) {
  let #(id, title, work) = case active {
    None -> #("", "Meus quadros", directory(items))
    Some(b) -> #(b.id, b.title, board_view(b))
  }
  layout(user, items, id, title, work)
}

pub fn hub(user: auth.User, items: List(boards.Summary), section: String) {
  let notifications = section == "notificacoes"
  let title = case notifications {
    True -> "Notificações"
    False -> "Minhas tarefas"
  }
  layout(
    user,
    items,
    section,
    title,
    h.section([a.class("hub"), c.attr("data-hub", section)], [
      h.h1([], [text(title)]),
      case notifications {
        True ->
          h.label([a.class("hub-toggle")], [
            h.input([a.id("notifications-unread"), a.type_("checkbox")]),
            text("Somente não lidas"),
          ])
        False -> none()
      },
      h.p([a.id("hub-status"), a.class("muted"), c.attr("role", "status")], [
        text("Carregando…"),
      ]),
      h.div([a.id("hub-items")], []),
      h.button(
        [
          a.id("hub-next"),
          a.type_("button"),
          a.class("secondary"),
          a.hidden(True),
        ],
        [text("Carregar mais")],
      ),
    ]),
  )
}

fn layout(
  user: auth.User,
  items: List(boards.Summary),
  id: String,
  title: String,
  work,
) {
  c.document(
    title,
    h.div([a.id("workspace")], [
      rail(items, id, user),
      h.main([a.id("main")], [top(), work]),
      dialogs.account(user),
    ]),
  )
}
