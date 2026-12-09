import gleam/list
import lustre/attribute as a
import lustre/element.{type Element, element, text}
import lustre/element/html as h

pub fn attr(key: String, v: String) {
  a.attribute(key, v)
}

pub fn brand() {
  h.a([a.href("/"), a.class("brand"), attr("aria-label", "Kanbeam · início")], [
    h.span([a.class("mark"), attr("aria-hidden", "true")], [
      h.i([], []),
      h.i([], []),
      h.i([], []),
    ]),
    text("Kanbeam"),
  ])
}

pub fn button(label: String, target: String, style: String) {
  h.button([a.type_("button"), a.class(style), attr("data-open", target)], [
    text(label),
  ])
}

pub fn input(
  label: String,
  name: String,
  kind: String,
  value: String,
  props: List(a.Attribute(m)),
) {
  h.label([], [
    text(label),
    h.input([a.type_(kind), a.name(name), a.value(value), ..props]),
  ])
}

pub fn hidden(name: String, value: String) {
  h.input([a.name(name), a.value(value), a.type_("hidden")])
}

pub fn choice(label: String, name: String, options: List(Element(m))) {
  h.label([], [text(label), h.select([a.name(name)], options)])
}

pub fn option(value: String, label: String) {
  h.option([a.value(value)], label)
}

pub fn form(url: String, children: List(Element(m)), submit: String) {
  h.form(
    [attr("method", "post"), a.attribute("action", url)],
    list.append(children, [
      h.p([a.class("form-error"), attr("role", "alert")], []),
      h.button([a.type_("submit"), a.class("primary")], [text(submit)]),
    ]),
  )
}

pub fn dialog(id: String, title: String, children: List(Element(m))) {
  element("dialog", [a.id(id), attr("aria-labelledby", id <> "-title")], [
    h.header([], [
      h.h2([a.id(id <> "-title")], [text(title)]),
      h.button(
        [
          a.type_("button"),
          a.class("icon"),
          attr("data-close", ""),
          attr("aria-label", "Fechar"),
        ],
        [text("×")],
      ),
    ]),
    ..children
  ])
}

pub fn document(title: String, content: Element(m)) {
  element("html", [attr("lang", "pt-BR")], [
    h.head([], [
      element("meta", [attr("charset", "utf-8")], []),
      element(
        "meta",
        [
          a.name("viewport"),
          attr("content", "width=device-width, initial-scale=1"),
        ],
        [],
      ),
      element("title", [], [text(title <> " · Kanbeam")]),
      element(
        "link",
        [attr("rel", "stylesheet"), a.href("/assets/workspace.css")],
        [],
      ),
      element("script", [attr("src", "/assets/theme.js")], []),
      element(
        "script",
        [attr("src", "/assets/task-workspace.js"), attr("defer", "")],
        [],
      ),
      element(
        "script",
        [attr("src", "/assets/workspace.js"), attr("defer", "")],
        [],
      ),
    ]),
    h.body([], [
      h.a([a.href("#main"), a.class("skip")], [text("Ir para o conteúdo")]),
      content,
      h.div(
        [a.id("notice"), attr("role", "status"), attr("aria-live", "polite")],
        [],
      ),
    ]),
  ])
  |> element.to_document_string
}
