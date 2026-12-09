import gleam/int
import gleam/list
import gleam/option
import kanbeam/auth
import kanbeam/ui/components as c
import kanbeam/ui/snapshot.{type Board}
import lustre/attribute as a
import lustre/element.{fragment, none, text}
import lustre/element/html as h

fn title_input(label: String, max: String) {
  c.input(label, "title", "text", "", [
    a.required(True),
    c.attr("maxlength", max),
  ])
}

pub fn account(user: auth.User) {
  fragment([
    c.dialog("new-board", "Criar quadro", [
      c.form(
        "/api/boards",
        [title_input("Nome do quadro", "120")],
        "Criar quadro",
      ),
    ]),
    c.dialog("profile", "Meu perfil", [
      h.p([a.class("muted")], [text(user.email)]),
      c.form(
        "/api/profile",
        [
          c.input("Nome", "name", "text", user.name, [
            a.required(True),
            c.attr("maxlength", "80"),
          ]),
        ],
        "Salvar nome",
      ),
      c.button("Meu GitHub", "github-account", "secondary"),
      c.form("/api/logout", [], "Sair da conta"),
    ]),
    c.dialog("github-account", "Meu GitHub", [
      h.p([a.id("github-account-status"), c.attr("role", "status")], []),
      h.div([a.id("github-account-content")], []),
    ]),
  ])
}

fn command(b: Board, kind: String, children, submit: String) {
  c.form("/api/boards/" <> b.id, [c.hidden("action", kind), ..children], submit)
}

fn remove(b: Board, kind: String, label: String) {
  h.div([a.class("destructive")], [
    command(b, kind, [c.hidden("item", "")], label),
  ])
}

fn label_choices(b: Board, name: String) {
  h.div(
    [a.class("label-options")],
    list.map(b.labels, fn(label) {
      h.label([a.class("label-row"), c.attr("data-label-row", "")], [
        h.input([a.type_("checkbox"), a.name(name), a.value(label.id)]),
        h.span(
          [a.class("label-chip"), c.attr("data-label-color", label.color)],
          [text(label.name)],
        ),
        h.small([], [text(label.description)]),
      ])
    }),
  )
}

fn labels(b: Board) {
  let inputs = [
    title_input("Nome da etiqueta", "50"),
    c.input("Cor", "color", "color", "#388465", []),
    c.input("Descrição (opcional)", "description", "text", "", [
      c.attr("maxlength", "255"),
    ]),
  ]
  c.dialog("labels", "Etiquetas do quadro", [
    h.details([], [
      h.summary([], [text("Criar etiqueta")]),
      command(b, "label.create", inputs, "Criar etiqueta"),
    ]),
    c.input("Pesquisar etiquetas", "q", "search", "", [
      c.attr("data-label-search", ""),
    ]),
    h.div(
      [a.class("label-library")],
      list.map(b.labels, fn(label) {
        h.details([c.attr("data-label-row", "")], [
          h.summary([], [
            h.span(
              [a.class("label-chip"), c.attr("data-label-color", label.color)],
              [text(label.name)],
            ),
            h.small([a.class("muted")], [text(label.description)]),
          ]),
          command(
            b,
            "label.edit",
            [
              c.hidden("label", label.id),
              c.input("Nome da etiqueta", "title", "text", label.name, [
                a.required(True),
                c.attr("maxlength", "50"),
              ]),
              c.input("Cor", "color", "color", label.color, []),
              c.input(
                "Descrição (opcional)",
                "description",
                "text",
                label.description,
                [c.attr("maxlength", "255")],
              ),
            ],
            "Salvar etiqueta",
          ),
          command(
            b,
            "label.delete",
            [c.hidden("label", label.id)],
            "Excluir etiqueta",
          ),
        ])
      }),
    ),
  ])
}

fn label_filter(b: Board) {
  c.dialog("label-filter", "Filtrar tarefas", [
    h.form([a.id("label-filter-form")], [
      h.div([a.class("pair")], [
        c.choice("Responsável", "assignee", [
          c.option("", "Todos"),
          c.option("unassigned", "Sem responsável"),
          ..list.map(b.members, fn(m) { c.option(m.id, m.name) })
        ]),
        c.choice("Prioridade", "priority", [
          c.option("", "Todas"),
          c.option("high", "Alta"),
          c.option("medium", "Média"),
          c.option("low", "Baixa"),
        ]),
      ]),
      c.input("Pesquisar etiquetas", "q", "search", "", [
        c.attr("data-label-search", ""),
      ]),
      h.p([a.class("muted")], [
        text("As tarefas devem ter todas as etiquetas selecionadas."),
      ]),
      label_choices(b, "filter-label"),
      h.button([a.type_("submit"), a.class("primary")], [text("Aplicar filtro")]),
      h.button(
        [a.type_("button"), a.class("quiet"), c.attr("data-clear-labels", "")],
        [text("Limpar filtro")],
      ),
    ]),
  ])
}

fn archive(b: Board) {
  c.dialog("archive", "Tarefas arquivadas", [
    h.form([a.id("archive-search")], [
      c.input("Pesquisar tarefas", "q", "search", "", [
        c.attr("maxlength", "120"),
      ]),
      h.div([a.class("pair")], [
        c.choice("Coluna", "lane", [
          c.option("", "Todas"),
          ..list.map(b.lanes, fn(l) { c.option(l.id, l.title) })
        ]),
        c.choice("Prioridade", "priority", [
          c.option("", "Todas"),
          c.option("high", "Alta"),
          c.option("medium", "Média"),
          c.option("low", "Baixa"),
        ]),
      ]),
      case b.labels {
        [] -> none()
        _ ->
          h.details([], [
            h.summary([], [text("Etiquetas")]),
            label_choices(b, "archive-label"),
          ])
      },
      h.button([a.type_("submit"), a.class("secondary")], [text("Buscar")]),
    ]),
    h.p(
      [a.id("archive-status"), c.attr("role", "status"), a.class("muted")],
      [],
    ),
    h.ul([a.id("archive-list"), a.class("archive-list")], []),
    h.div([a.class("lane-pages")], [
      h.button(
        [
          a.type_("button"),
          a.class("quiet"),
          c.attr("data-archive-back", ""),
          a.hidden(True),
        ],
        [text("Anterior")],
      ),
      h.button(
        [
          a.type_("button"),
          a.class("quiet"),
          c.attr("data-archive-next", ""),
          a.hidden(True),
        ],
        [text("Próxima página")],
      ),
    ]),
  ])
}

fn tasks(b: Board) {
  let people = list.map(b.members, fn(m) { c.option(m.id, m.name) })
  let lanes = list.map(b.lanes, fn(l) { c.option(l.id, l.title) })
  c.dialog("task", "Tarefa", [
    command(
      b,
      "task.create",
      [
        c.hidden("item", ""),
        c.hidden("lane", ""),
        title_input("Título", "200"),
        h.label([], [
          text("Descrição"),
          h.textarea(
            [
              a.name("description"),
              c.attr("maxlength", "8000"),
              c.attr("rows", "4"),
            ],
            "",
          ),
        ]),
        h.div([a.class("pair")], [
          c.choice("Prioridade", "priority", [
            c.option("medium", "Média"),
            c.option("high", "Alta"),
            c.option("low", "Baixa"),
          ]),
          c.choice("Responsável", "assignee", [
            c.option("", "Sem responsável"),
            ..people
          ]),
        ]),
        h.div([a.class("pair")], [
          c.input("Prazo", "due_date", "date", "", []),
          c.input("Motivo do bloqueio", "blocked_reason", "text", "", [
            c.attr("maxlength", "300"),
          ]),
        ]),
      ],
      "Salvar tarefa",
    ),
    h.section(
      [a.id("task-conflict"), a.class("task-conflict"), a.hidden(True)],
      [],
    ),
    h.div([a.id("task-share"), a.class("task-share"), a.hidden(True)], [
      h.a([a.id("task-link"), a.class("quiet")], [text("Link da tarefa")]),
      h.button(
        [a.type_("button"), a.class("quiet"), c.attr("data-copy-task", "")],
        [text("Copiar link")],
      ),
    ]),
    h.details([a.class("task-labels"), a.hidden(True)], [
      h.summary([], [text("Etiquetas da tarefa")]),
      c.input("Pesquisar etiquetas", "q", "search", "", [
        c.attr("data-label-search", ""),
      ]),
      label_choices(b, "task-label"),
      h.p([a.class("form-error"), c.attr("role", "alert")], []),
    ]),
    h.section([a.id("task-github"), a.hidden(True)], [
      h.p([a.class("github-task-status")], []),
      case b.role == "owner" {
        True ->
          h.details([a.class("github-create"), a.hidden(True)], [
            h.summary([], [text("Criar issue no GitHub")]),
            command(
              b,
              "github.create_issue",
              [
                c.hidden("item", ""),
                c.choice("Repositório", "integration", []),
              ],
              "Criar issue",
            ),
          ])
        False -> none()
      },
    ]),
    case b.role == "viewer" {
      True -> none()
      False ->
        h.div([a.class("existing-task")], [
          h.details([a.id("task-move")], [
            h.summary([], [text("Mover tarefa")]),
            command(
              b,
              "task.move",
              [
                c.hidden("item", ""),
                h.div([a.class("pair")], [
                  c.choice("Coluna de destino", "lane", lanes),
                  c.choice("Onde inserir", "placement", [
                    c.option("exact", "Posição exata"),
                    c.option("top", "Início da coluna"),
                    c.option("bottom", "Fim da coluna"),
                  ]),
                ]),
                c.input("Posição (1 em diante)", "place", "number", "1", [
                  a.required(True),
                  c.attr("min", "1"),
                ]),
              ],
              "Mover",
            ),
          ]),
          command(b, "task.archive", [c.hidden("item", "")], "Arquivar tarefa"),
          remove(b, "task.delete", "Excluir tarefa"),
        ])
    },
    h.div([a.id("task-collaboration"), a.hidden(True)], [
      h.p([a.id("task-extra-status"), c.attr("role", "status")], []),
      h.details([a.id("task-checklist")], [
        h.summary([a.id("task-checklist-title")], [text("Checklist")]),
        h.div([a.id("task-checklist-content")], []),
      ]),
      h.details([a.id("task-comments")], [
        h.summary([], [text("Comentários")]),
        h.div([a.id("task-comments-content")], []),
      ]),
    ]),
  ])
}

fn role_label(role: String) {
  case role {
    "owner" -> "Proprietário"
    "editor" -> "Editor"
    _ -> "Leitor"
  }
}

fn participants(b: Board) {
  c.dialog("members", "Participantes", [
    h.ul(
      [a.class("member-list")],
      list.map(b.members, fn(m) {
        h.li([], [
          h.span([], [
            h.strong([], [text(m.name)]),
            h.small([], [text(m.email)]),
          ]),
          h.span([], [text(role_label(m.role))]),
          case b.role == "owner" && m.role != "owner" {
            True ->
              command(
                b,
                "member.remove",
                [c.hidden("email", m.email)],
                "Remover",
              )
            False -> none()
          },
        ])
      }),
    ),
    case b.role == "owner" {
      True ->
        command(
          b,
          "member.set",
          [
            h.h3([], [text("Adicionar ou alterar acesso")]),
            c.input("E-mail de uma conta existente", "email", "email", "", [
              a.required(True),
            ]),
            c.choice("Permissão", "role", [
              c.option("editor", "Editor"),
              c.option("viewer", "Leitor"),
            ]),
          ],
          "Salvar acesso",
        )
      False -> none()
    },
  ])
}

fn activity(kind: String) {
  case kind {
    "board.rename" -> "renomeou o quadro"
    "task.create" -> "criou a tarefa"
    "task.edit" -> "editou a tarefa"
    "task.move" -> "moveu a tarefa"
    "task.delete" -> "excluiu a tarefa"
    "task.archive" -> "arquivou a tarefa"
    "task.restore" -> "restaurou a tarefa"
    "task.comment" -> "comentou na tarefa"
    "checklist.add"
    | "checklist.toggle"
    | "checklist.edit"
    | "checklist.remove"
    | "checklist.apply"
    | "checklist.template_save" -> "atualizou a checklist de"
    "checklist.template_delete" -> "removeu o modelo"
    "lane.flow" -> "ajustou os limites da coluna"
    "task.auto_archive" -> "arquivou automaticamente"
    "label.create" -> "criou a etiqueta"
    "label.edit" -> "editou a etiqueta"
    "label.delete" -> "excluiu a etiqueta"
    "task.label_add" -> "adicionou a etiqueta"
    "task.label_remove" -> "removeu a etiqueta"
    "lane.create" -> "criou a coluna"
    "lane.rename" -> "renomeou a coluna"
    "lane.move" -> "moveu uma coluna"
    "lane.delete" -> "excluiu uma coluna"
    "member.remove" -> "removeu o acesso de"
    "member.set" -> "atualizou o acesso de"
    _ -> "atualizou o quadro"
  }
}

pub fn board(b: Board) {
  fragment([
    tasks(b),
    case b.role == "owner" {
      True ->
        c.dialog("github-settings", "Integrações do quadro", [
          h.p(
            [
              a.id("github-settings-status"),
              c.attr("role", "status"),
              a.class("muted"),
            ],
            [],
          ),
          c.button("Meu GitHub", "github-account", "secondary"),
          h.div([a.id("github-settings-content")], []),
        ])
      False -> none()
    },
    participants(b),
    archive(b),
    label_filter(b),
    case b.role == "viewer" {
      True -> none()
      False -> labels(b)
    },
    c.dialog("history", "Histórico do quadro", [
      case b.history {
        [] -> h.p([], [text("As próximas alterações aparecerão aqui.")])
        items ->
          h.ol(
            [a.class("history")],
            list.map(items, fn(ch) {
              h.li([], [
                h.small([], [text(ch.date <> " UTC")]),
                h.strong([], [text(ch.author)]),
                text(" " <> activity(ch.action) <> " " <> ch.subject),
              ])
            }),
          )
      },
    ]),
    c.dialog("board-settings", "Opções do quadro", [
      h.p([a.class("muted")], [text("Seu acesso · " <> role_label(b.role))]),
      case b.role == "viewer" {
        True -> none()
        False ->
          command(
            b,
            "board.rename",
            [
              c.input("Nome do quadro", "title", "text", b.title, [
                a.required(True),
                c.attr("maxlength", "120"),
              ]),
            ],
            "Salvar nome",
          )
      },
      case b.role == "owner" {
        True ->
          fragment([
            c.button("Integrações", "github-settings", "secondary"),
            command(
              b,
              "board.archive_settings",
              [
                c.choice(
                  "Arquivar tarefas concluídas após",
                  "days",
                  list.map(
                    [
                      #("", "Nunca"),
                      #("7", "7 dias"),
                      #("15", "15 dias"),
                      #("30", "30 dias"),
                      #("60", "60 dias"),
                      #("90", "90 dias"),
                    ],
                    fn(pair) {
                      let value =
                        b.archive_days
                        |> option.map(int.to_string)
                        |> option.unwrap("")
                      h.option(
                        [a.value(pair.0), a.selected(pair.0 == value)],
                        pair.1,
                      )
                    },
                  ),
                ),
              ],
              "Salvar arquivamento",
            ),
            remove(b, "board.delete", "Excluir quadro"),
          ])
        False -> none()
      },
      case b.role == "viewer" {
        True -> none()
        False -> c.button("Gerenciar etiquetas", "labels", "secondary")
      },
    ]),
    case b.role == "viewer" {
      True -> none()
      False ->
        fragment([
          c.dialog("new-lane", "Criar coluna", [
            command(
              b,
              "lane.create",
              [title_input("Nome da coluna", "100")],
              "Criar coluna",
            ),
          ]),
          c.dialog("lane-settings", "Opções da coluna", [
            command(
              b,
              "lane.rename",
              [c.hidden("item", ""), title_input("Nome da coluna", "100")],
              "Salvar nome",
            ),
            command(
              b,
              "lane.move",
              [
                c.hidden("item", ""),
                c.input("Posição da coluna", "place", "number", "1", [
                  a.required(True),
                  c.attr("min", "1"),
                ]),
              ],
              "Mover coluna",
            ),
            command(
              b,
              "lane.flow",
              [
                c.hidden("item", ""),
                h.div([a.class("pair")], [
                  c.input("Limite de tarefas ativas", "limit", "number", "", [
                    c.attr("min", "1"),
                    c.attr("max", "100000"),
                    c.attr("placeholder", "Sem limite"),
                  ]),
                  c.input(
                    "Sinalizar tarefa parada após dias",
                    "days",
                    "number",
                    "",
                    [
                      c.attr("min", "1"),
                      c.attr("max", "365"),
                      c.attr("placeholder", "Desativado"),
                    ],
                  ),
                ]),
              ],
              "Salvar limites",
            ),
            case b.role == "owner" {
              True ->
                command(
                  b,
                  "lane.completion",
                  [
                    c.hidden("item", ""),
                    c.choice(
                      "As tarefas nesta coluna contam como concluídas?",
                      "completed",
                      [
                        c.option("false", "Não"),
                        c.option("true", "Sim"),
                      ],
                    ),
                  ],
                  "Salvar conclusão",
                )
              False -> none()
            },
            remove(b, "lane.delete", "Excluir coluna vazia"),
          ]),
        ])
    },
  ])
}
