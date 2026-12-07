"use strict";

const $ = (selector, root = document) => root.querySelector(selector);
const $$ = (selector, root = document) => Array.from(root.querySelectorAll(selector));
const board = () => $("#board");
const revision = () => Number(board()?.dataset.version || 0);
let desiredVersion = revision();
let refreshing = false;
let refreshAgain = false;
let socket;
let reconnectTimer;
let retry = 500;
let leaving = false;
let presence = "";
let announcement;
let dragged;

function announce(message) {
  $("#notice").textContent = message;
  clearTimeout(announcement);
  announcement = setTimeout(() => { $("#notice").textContent = ""; }, 5500);
}

function status(message, live = false) {
  const indicator = $("#sync");
  if (indicator) {
    indicator.textContent = message;
    indicator.dataset.live = String(live);
  }
}

async function post(url, fields) {
  const response = await fetch(url, {
    method: "POST", body: fields,
    headers: { "Content-Type": "application/x-www-form-urlencoded" }
  });
  const result = await response.json();
  if (!response.ok) {
    const failure = new Error(result.error || "Não foi possível salvar.");
    failure.status = response.status;
    throw failure;
  }
  return result;
}

function activeDialog() { return $("dialog[open]"); }

async function refresh(force = false) {
  if (!board() || leaving) return;
  if (activeDialog() || dragged) {
    refreshAgain = true;
    if (desiredVersion > revision()) status("Alterações aguardando revisão");
    return;
  }
  if (refreshing) { refreshAgain = true; return; }
  if (!force && desiredVersion <= revision() && !refreshAgain) return;
  refreshing = true;
  refreshAgain = false;
  try {
    const response = await fetch(location.pathname, { headers: { Accept: "text/html" }, cache: "no-store" });
    if ([401, 403, 404].includes(response.status)) { location.replace("/"); return; }
    if (!response.ok) throw new Error();
    const doc = new DOMParser().parseFromString(await response.text(), "text/html");
    const next = $("#board", doc);
    if (!next || activeDialog() || dragged) { refreshAgain = true; return; }
    if (Number(next.dataset.version) < revision()) return;
    const focus = document.activeElement?.id;
    const lanes = $(".lanes", board());
    const oldLanes = new Map($$(".lane", lanes).map(lane => [lane.dataset.lane, lane]));
    for (const incoming of $$(".lane", next)) {
      const previous = oldLanes.get(incoming.dataset.lane);
      if (previous?.isEqualNode(incoming)) incoming.replaceWith(previous);
    }
    const offset = lanes.scrollLeft;
    board().replaceWith(next);
    if (focus) document.getElementById(focus)?.focus({ preventScroll: true });
    $(".lanes", board()).scrollLeft = offset;
    $("#sidebar nav").replaceWith($("#sidebar nav", doc));
    document.title = doc.title;
    desiredVersion = Math.max(desiredVersion, revision());
    if (socket?.readyState === WebSocket.OPEN) status(presence || "Conectado", true);
    else status("Reconectando…");
  } catch {
    status("Sem conexão · tentando novamente");
    setTimeout(() => refresh(true), 3000);
    return;
  } finally { refreshing = false; }
  if (refreshAgain || desiredVersion > revision()) queueMicrotask(() => refresh());
}

function connect() {
  if (!board() || leaving) return;
  const url = new URL("/live/" + board().dataset.id, location.href);
  url.protocol = location.protocol === "https:" ? "wss:" : "ws:";
  socket = new WebSocket(url);
  socket.onmessage = event => {
    const update = JSON.parse(event.data);
    if (!Number.isInteger(update.version) || !Number.isInteger(update.online)) return;
    desiredVersion = Math.max(desiredVersion, update.version);
    presence = update.online + " online";
    retry = 500;
    status(presence, true);
    refresh();
  };
  socket.onclose = () => {
    if (leaving) return;
    status("Reconectando…");
    // Recheck access even when a dialog is open. A revoked session must leave.
    fetch("/api/boards/" + board().dataset.id, { cache: "no-store" }).then(response => {
      if ([401,403,404].includes(response.status)) location.replace("/");
    }).catch(() => {});
    reconnectTimer = setTimeout(connect, retry + Math.random() * 300);
    retry = Math.min(retry * 2, 12000);
  };
}

function setField(form, name, value) {
  const field = form.elements.namedItem(name);
  if (field) field.value = value;
}

function openDialog(id, trigger) {
  const dialog = document.getElementById(id);
  if (!dialog) return;
  const lane = trigger?.closest(".lane");
  const card = trigger?.closest(".card");
  for (const form of $$("form", dialog)) {
    form.reset();
    delete form.dataset.retryKey;
    form.dataset.version = String(revision());
    $(".form-error", form).textContent = "";
  }
  if (id === "task") {
    const edit = $("form", dialog);
    const readOnly = board().dataset.role === "viewer";
    setField(edit, "action", card ? "task.edit" : "task.create");
    setField(edit, "lane", lane.dataset.lane);
    setField(edit, "title", card ? $(".card-title",card).textContent : "");
    setField(edit, "description", card ? $(".card-summary",card)?.textContent || "" : "");
    setField(edit, "priority", card?.dataset.priority || "medium");
    setField(edit, "assignee", card?.dataset.assignee || "");
    $("h2",dialog).textContent = card ? (readOnly ? "Detalhes da tarefa" : "Editar tarefa") : "Criar tarefa";
    const extras = $(".existing-task",dialog);
    if (extras) extras.hidden = !card;
    for (const control of edit.elements) control.disabled = readOnly;
    $("button[type=submit]",edit).hidden = readOnly;
    if (card) {
      const index = $$(".card",lane).indexOf(card);
      for (const form of $$("form",dialog)) {
        setField(form,"item",card.dataset.card);
        setField(form,"lane",lane.dataset.lane);
        setField(form,"place",String(index+1));
      }
    }
  }
  if (id === "lane-settings") {
    for (const form of $$("form",dialog)) {
      setField(form,"item",lane.dataset.lane);
      setField(form,"title",$("h2",lane).textContent);
      setField(form,"place",String($$(".lane").indexOf(lane)+1));
    }
  }
  dialog.showModal();
  ($("input:not([type=hidden]):not(:disabled)",dialog) || $("button",dialog))?.focus();
}

document.addEventListener("click", event => {
  const button = event.target.closest("button");
  if (!button) return;
  if (button.hasAttribute("data-theme")) {
    const next = document.documentElement.dataset.theme === "dark" ? "light" : "dark";
    document.documentElement.dataset.theme = next;
    try { localStorage.setItem("kanbeam.theme", next); } catch {}
  } else if (button.hasAttribute("data-menu")) {
    button.setAttribute("aria-expanded", String($("#sidebar").classList.toggle("open")));
  } else if (button.hasAttribute("data-close")) {
    button.closest("dialog").close();
  } else if (button.dataset.open) {
    openDialog(button.dataset.open, button);
  } else if (button.dataset.card) {
    openDialog("task", button);
  }
});
document.addEventListener("close", () => { if (refreshAgain || desiredVersion > revision()) refresh(true); }, true);
document.addEventListener("keydown", event => {
  if (event.key.toLowerCase() !== "n" || event.ctrlKey || event.altKey || event.metaKey || activeDialog()
      || event.target.closest("input,textarea,select,[contenteditable]")) return;
  const trigger = $(".add-task");
  if (trigger) { event.preventDefault(); openDialog("task", trigger); }
});

document.addEventListener("submit", async event => {
  const form = event.target;
  event.preventDefault();
  const submit = $("button[type=submit]",form);
  if (submit.disabled) return;
  const data = new URLSearchParams(new FormData(form));
  const action = data.get("action") || "";
  if (action.endsWith(".delete") || action === "member.remove") {
    const messages = {"board.delete":"Excluir o quadro com todas as tarefas e o histórico?",
      "lane.delete":"Excluir esta coluna vazia?", "task.delete":"Excluir esta tarefa?", "member.remove":"Remover o acesso deste participante?"};
    if (!window.confirm(messages[action])) return;
  }
  if (data.has("place")) {
    data.set("position", String(Number(data.get("place")) - 1));
    data.delete("place");
  }
  if (action) data.set("version", form.dataset.version || String(revision()));
  if (action || form.getAttribute("action") === "/api/boards") {
    const signature = data.toString();
    if (signature !== form.dataset.signature || !form.dataset.retryKey) {
      form.dataset.signature = signature;
      form.dataset.retryKey = crypto.randomUUID();
    }
    data.set("key", form.dataset.retryKey);
  }
  const error = $(".form-error",form);
  error.textContent = "";
  submit.disabled = true;
  form.setAttribute("aria-busy","true");
  try {
    const result = await post(form.getAttribute("action"),data);
    delete form.dataset.retryKey;
    if (result.recovery) {
      form.reset();
      $("#recovery-code").textContent = result.recovery;
      $("#recovery").showModal();
    } else if (result.next || action === "board.delete") {
      location.assign(result.next || "/");
    } else {
      form.closest("dialog")?.close();
      desiredVersion = Math.max(desiredVersion, result.version);
      await refresh(true);
      announce("Alteração salva.");
    }
  } catch (failure) {
    error.textContent = failure.status ? failure.message : "Conexão interrompida. Tente salvar novamente.";
    if (failure.status === 409) {
      error.textContent += " Feche esta janela e abra a tarefa ou opção novamente.";
      refreshAgain = true;
    }
  } finally {
    submit.disabled = false;
    form.removeAttribute("aria-busy");
  }
});

document.addEventListener("dragstart", event => {
  const card = event.target.closest('.card[draggable="true"]');
  if (!card) return;
  dragged = {card, version:revision(), key:crypto.randomUUID()};
  event.dataTransfer.effectAllowed = "move";
  event.dataTransfer.setData("text/plain", card.dataset.card);
});
function clearDrop() {
  for (const el of $$("[data-drop],[data-before]")) { delete el.dataset.drop; delete el.dataset.before; }
}
document.addEventListener("dragover", event => {
  const lane = event.target.closest(".lane");
  if (!dragged || !lane) return;
  event.preventDefault();
  clearDrop();
  lane.dataset.drop = "";
  const card = event.target.closest(".card");
  if (card && card !== dragged.card) card.dataset.before = "";
});
document.addEventListener("drop", async event => {
  const lane = event.target.closest(".lane");
  if (!dragged || !lane) return;
  event.preventDefault();
  const {card,version,key} = dragged;
  const before = event.target.closest(".card");
  const remaining = $$(".card",lane).filter(other => other !== card);
  clearDrop();
  dragged = null;
  if (card === before) return;
  const position = before ? remaining.indexOf(before) : remaining.length;
  const data = new URLSearchParams({ action:"task.move", key, version, item:card.dataset.card, lane:lane.dataset.lane, position });
  try {
    const result = await post("/api/boards/"+board().dataset.id,data);
    desiredVersion = Math.max(desiredVersion,result.version);
    await refresh(true);
  } catch (failure) { announce(failure.message); await refresh(true); }
});
document.addEventListener("dragend", () => { dragged = null; clearDrop(); refresh(); });
window.addEventListener("pagehide", () => { leaving = true; clearTimeout(reconnectTimer); socket?.close(); });
window.addEventListener("pageshow", event => { if (event.persisted) location.reload(); });
connect();
