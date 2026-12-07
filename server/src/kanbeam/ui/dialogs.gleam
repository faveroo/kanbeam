import gleam/list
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
      c.form("/api/logout", [], "Sair da conta"),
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
      ],
      "Salvar tarefa",
    ),
    case b.role == "viewer" {
      True -> none()
      False ->
        h.div([a.class("existing-task")], [
          h.details([], [
            h.summary([], [text("Mover tarefa")]),
            command(
              b,
              "task.move",
              [
                c.hidden("item", ""),
                h.div([a.class("pair")], [
                  c.choice("Coluna de destino", "lane", lanes),
                  c.input("Posição (1 em diante)", "place", "number", "1", [
                    a.required(True),
                    c.attr("min", "1"),
                  ]),
                ]),
              ],
              "Mover",
            ),
          ]),
          remove(b, "task.delete", "Excluir tarefa"),
        ])
    },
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
    participants(b),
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
        True -> remove(b, "board.delete", "Excluir quadro")
        False -> none()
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
            remove(b, "lane.delete", "Excluir coluna vazia"),
          ]),
        ])
    },
  ])
}
