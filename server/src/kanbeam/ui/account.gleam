import gleam/list
import kanbeam/ui/components as c
import lustre/attribute as a
import lustre/element.{text}
import lustre/element/html as h

pub fn unavailable(message: String) {
  c.document(
    "Acesso ao quadro",
    h.main([a.id("main"), a.class("account-panel")], [
      h.h1([], [text("Acesso ao quadro")]),
      h.p([], [text(message)]),
      h.nav([a.class("account-links")], [
        h.a([a.href("/")], [text("Voltar aos meus quadros")]),
      ]),
    ]),
  )
}

pub fn page(mode: String) {
  let #(heading, submit) = case mode {
    "register" -> #("Crie sua conta", "Criar conta")
    "recover" -> #("Recupere sua conta", "Redefinir senha")
    _ -> #("Entre no seu espaço", "Entrar")
  }
  let email =
    c.input("E-mail", "email", "email", "", [
      a.required(True),
      c.attr("autocomplete", "email"),
      c.attr("maxlength", "254"),
    ])
  let password = case mode {
    "login" ->
      c.input("Senha", "password", "password", "", [
        a.required(True),
        c.attr("autocomplete", "current-password"),
      ])
    _ ->
      c.input("Senha · mínimo de 12 caracteres", "password", "password", "", [
        a.required(True),
        c.attr("minlength", "12"),
        c.attr("autocomplete", "new-password"),
      ])
  }
  let fields = case mode {
    "register" -> [
      c.input("Seu nome", "name", "text", "", [
        a.required(True),
        c.attr("maxlength", "80"),
        c.attr("autocomplete", "name"),
      ]),
      email,
      password,
    ]
    "recover" -> [
      email,
      c.input("Código de recuperação", "code", "text", "", [
        a.required(True),
        c.attr("autocomplete", "off"),
      ]),
      password,
    ]
    _ -> [email, password]
  }
  let links =
    [
      #("login", "Entrar"),
      #("register", "Criar conta"),
      #("recover", "Recuperar senha"),
    ]
    |> list.filter(fn(link) { link.0 != mode })
    |> list.map(fn(link) {
      h.a([a.href("/account/" <> link.0)], [text(link.1)])
    })
  c.document(
    heading,
    h.div([a.class("account")], [
      h.header([a.class("account-top")], [
        c.brand(),
        h.button([c.attr("data-theme", ""), a.class("quiet")], [
          text("Alternar tema"),
        ]),
      ]),
      h.main([a.id("main"), a.class("account-panel")], [
        h.h1([], [text(heading)]),
        c.form("/api/auth/" <> mode, fields, submit),
        h.nav([a.class("account-links"), c.attr("aria-label", "Conta")], links),
      ]),
      c.dialog("recovery", "Guarde o código de recuperação", [
        h.p([], [
          text(
            "Este código permite redefinir sua senha. Salve-o em um local seguro antes de entrar.",
          ),
        ]),
        h.output([a.id("recovery-code")], []),
        h.a([a.class("primary"), a.href("/account/login")], [
          text("Ir para o login"),
        ]),
      ]),
    ]),
  )
}
