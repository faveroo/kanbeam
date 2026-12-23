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
const lanePages = new WeakMap();
let archivePages = [""];
let nextArchive;
let editingCard;
let labelBusy = false;
let githubAccountRequest = 0;
let githubSettingsRequest = 0;

const boardApi = () => "/api/boards/" + board().dataset.id;
function boardFilters() {
  const query = new URLSearchParams(location.search);
  for (const name of [...query.keys()]) {
    if (!["q","labels","priority","assignee"].includes(name) || !query.get(name)) query.delete(name);
  }
  return query;
}

function applyBoardFilters(fields) {
  const query = boardFilters();
  for (const [name,value] of Object.entries(fields)) {
    if (value) query.set(name,value);
    else query.delete(name);
  }
  location.assign(location.pathname + (query.size ? "?" + query : ""));
}

function tintLabels(root = document) {
  for (const chip of $$("[data-label-color]", root)) {
    if (/^#[0-9a-f]{6}$/.test(chip.dataset.labelColor)) {
      chip.style.setProperty("--label-color", chip.dataset.labelColor);
    }
  }
}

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

function clearTaskLink() {
  const url = new URL(location.href);
  if (url.searchParams.has("task")) {
    url.searchParams.delete("task");
    history.replaceState(null,"",url);
  }
}

function closeDialog(dialog) {
  if (!dialog?.open) return;
  // Clear the deep link before refresh can replace the dialog. The native
  // close event is asynchronous and may not reach the document after removal.
  if (dialog.id === "task") clearTaskLink();
  dialog.close();
}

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
    const response = await fetch(location.pathname + location.search, { headers: { Accept: "text/html" }, cache: "no-store" });
    if ([401, 403, 404].includes(response.status)) { location.replace("/"); return; }
    if (!response.ok) throw new Error();
    const doc = new DOMParser().parseFromString(await response.text(), "text/html");
    const next = $("#board", doc);
    if (!next || activeDialog() || dragged) { refreshAgain = true; return; }
    if (Number(next.dataset.version) < revision()) return;
    const focus = document.activeElement?.id;
    const lanes = $(".lanes", board());
    tintLabels(next);
    const oldLanes = new Map($$(".lane", lanes).map(lane => [lane.dataset.lane, lane]));
    for (const incoming of $$(".lane", next)) {
      const previous = oldLanes.get(incoming.dataset.lane);
      if (previous && !lanePages.has(previous) && $(".cards", previous).isEqualNode($(".cards", incoming))) {
        $(".cards", incoming).replaceWith($(".cards", previous));
      }
    }
    const offset = lanes.scrollLeft;
    board().replaceWith(next);
    hydrateTaskSearch();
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

function element(tag, className, content) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (content) node.textContent = content;
  return node;
}

const priorityNames = {low:"Baixa",medium:"Média",high:"Alta"};
const githubStatus = {active:"Ativa",checking:"Verificando acesso",paused:"Pausada",
  blocked:"Acesso indisponível",synced:"Sincronizada",pending:"Sincronização pendente",
  leased:"Sincronização pendente",failed:"Falha de sincronização"};

function githubMark() {
  const icon = element("img");
  icon.src = "/assets/github-mark.svg";
  icon.alt = "GitHub";
  return icon;
}

function githubIssueLink(issue) {
  if (!issue || !/^[\w-]+\/[\w.-]+$/.test(issue.repository) || !Number.isSafeInteger(Number(issue.number))) {
    return null;
  }
  const link = element("a","github-card");
  link.href = "https://github.com/" + issue.repository + "/issues/" + issue.number;
  link.append(githubMark(), "#" + issue.number);
  link.setAttribute("aria-label","Abrir issue #" + issue.number + " no GitHub");
  return link;
}

function readGithubIssue(info) {
  const link = githubIssueLink(info);
  if (!link) return null;
  const block = element("span","github-issue");
  block.append(link, element("small","muted",githubStatus[info.status]));
  return block;
}

function setCardGithub(card, task) {
  const issue = task.github;
  const status = issue?.status || task.github_request || "";
  Object.assign(card.dataset, {githubRepo:issue?.repository || "",githubNumber:issue?.number || "",githubStatus:status});
  if (issue) {
    const meta = element("small","github-card");
    meta.append(githubMark(),"#" + issue.number);
    if (status !== "synced") meta.append(" · " + githubStatus[status]);
    card.append(meta);
  } else if (["pending","leased","failed"].includes(status)) {
    card.append(element("small","github-card",status === "failed" ? "Falha ao criar issue" : "Criação da issue pendente"));
  }
}

function appendLabels(parent, ids) {
  if (!ids.length) return;
  const catalog = new Map($$("#label-filter input[name=filter-label]").map(input => [input.value,input.parentElement]));
  const chips = element("span", "card-labels");
  for (const id of ids) {
    const row = catalog.get(id);
    if (!row) continue;
    const chip = $(".label-chip", row).cloneNode(true);
    chip.title = $("small", row).textContent;
    chips.append(chip);
  }
  if (chips.childElementCount) parent.append(chips);
}

function cardElement(task) {
  const card = element("button","card");
  card.type = "button";
  card.id = "card-" + task.id;
  card.draggable = board().dataset.role !== "viewer";
  Object.assign(card.dataset, {card:task.id, priority:task.priority, assignee:task.assignee,
    position:task.position, labels:task.labels.join(","), archived:task.archived || ""});
  card.append(element("strong","card-title",task.title));
  if (task.description) card.append(element("span","card-summary",task.description));
  const meta = element("span","card-meta");
  const priority = element("span","priority " + task.priority);
  const dot = element("i");
  dot.setAttribute("aria-hidden","true");
  priority.append(dot, priorityNames[task.priority]);
  meta.append(priority);
  const assignee = Array.from($("#task select[name=assignee]").options).find(option => option.value === task.assignee);
  if (assignee && task.assignee) meta.append(element("span","person",assignee.textContent));
  card.append(meta);
  appendLabels(card,task.labels);
  setCardGithub(card,task);
  card.append(taskIndicators(task));
  return card;
}

function cardRow(task) {
  const row = element("div","card-row");
  row.append(cardElement(task));
  if (board().dataset.role !== "viewer") {
    const move = element("button","card-move quiet","Mover");
    move.type = "button";
    move.dataset.quickMove = task.id;
    move.setAttribute("aria-label","Mover tarefa " + task.title);
    row.append(move);
  }
  return row;
}

async function readPage(path, query) {
  const reply = await fetch(boardApi() + path + "?" + query, {cache:"no-store"});
  if ([401,403,404].includes(reply.status)) { location.replace("/"); return null; }
  if (!reply.ok) throw new Error("Não foi possível carregar as tarefas.");
  return reply.json();
}

async function turnLanePage(button) {
  const lane = button.closest(".lane");
  const pages = lanePages.get(lane) || [-1];
  const forward = button.hasAttribute("data-page-next");
  const cursor = forward ? lane.dataset.next : pages.at(-2);
  $(".lane-pages",lane).inert = true;
  try {
    const query = boardFilters();
    query.set("after",cursor);
    const page = await readPage("/lanes/" + encodeURIComponent(lane.dataset.lane),query);
    if (!page || !lane.isConnected) return;
    if (page.version !== revision()) {
      desiredVersion = Math.max(desiredVersion,page.version);
      await refresh(true);
      return;
    }
    if (forward) pages.push(cursor); else pages.pop();
    lanePages.set(lane,pages);
    const cards = $(".cards",lane);
    cards.replaceChildren(...page.tasks.map(cardRow));
    tintLabels(cards);
    lane.dataset.next = page.next ?? "";
    $("[data-page-next]",lane).hidden = page.next === null;
    $("[data-page-back]",lane).hidden = pages.length === 1;
    $(".card",cards)?.focus();
  } catch (error) { announce(error.message); }
  finally { $(".lane-pages",lane).inert = false; }
}

async function showArchive(pages = [""]) {
  const dialog = $("#archive");
  const output = $("#archive-status");
  const query = new URLSearchParams(new FormData($("#archive-search")));
  query.set("after",pages.at(-1));
  query.set("labels",query.getAll("archive-label").join(","));
  query.delete("archive-label");
  if (dialog.getAttribute("aria-busy") === "true") return;
  dialog.setAttribute("aria-busy","true");
  output.textContent = "Carregando…";
  try {
    const page = await readPage("/archive",query);
    if (!page || !dialog.open) return;
    archivePages = pages;
    nextArchive = page.next;
    const rows = page.tasks.map(task => {
      const row = element("li");
      const title = element("strong");
      const link = element("a","",task.title);
      link.href = taskHref(board().dataset.id,task.id);
      title.append(link);
      row.append(title);
      const day = new Date(task.archived).toLocaleDateString("pt-BR");
      row.append(element("small","muted",day + " · " + priorityNames[task.priority]));
      if (task.description) row.append(element("p","card-summary",task.description));
      appendLabels(row,task.labels);
      const github = readGithubIssue(task.github);
      if (github) row.append(github);
      if (board().dataset.role !== "viewer") {
        const restore = element("button","quiet","Restaurar");
        restore.type = "button";
        restore.dataset.restore = task.id;
        restore.setAttribute("aria-label","Restaurar " + task.title);
        restore.dataset.version = page.version;
        row.append(restore);
      }
      return row;
    });
    $("#archive-list").replaceChildren(...rows);
    tintLabels(dialog);
    $("[data-archive-next]").hidden = nextArchive === null;
    $("[data-archive-back]").hidden = pages.length === 1;
    output.textContent = rows.length ? "" : "Nenhuma tarefa arquivada encontrada.";
  } catch (error) { output.textContent = error.message; }
  finally { dialog.removeAttribute("aria-busy"); }
}

async function restoreTask(button) {
  button.disabled = true;
  try {
    const key = button.dataset.retryKey ||= crypto.randomUUID();
    const result = await post(boardApi(), new URLSearchParams({action:"task.restore",
      item:button.dataset.restore,version:button.dataset.version,key}));
    desiredVersion = Math.max(desiredVersion,result.version);
    await showArchive();
    $("#archive-search input").focus();
    announce("Tarefa restaurada.");
  } catch (error) {
    $("#archive-status").textContent = error.message;
    if (error.status === 409) await showArchive();
  } finally { button.disabled = false; }
}

function renderTriagePreview(root, entry) {
  root.replaceChildren();
  if (entry.triage_pending) {
    root.append(element("p","muted","Consultando as issues recentes no GitHub…"));
  } else if (entry.triage_preview) {
    const items = entry.triage_preview.items;
    root.append(element("p","muted",items.length
      ? "Prévia das issues recentes · " + new Date(entry.triage_preview.created_at).toLocaleString("pt-BR")
      : "A consulta não encontrou issues recentes."));
    const states = {linked:"Já vinculada",detached:"Desvinculada",excluded:"Fora das regras"};
    const list = element("ul","triage-preview-list");
    for (const item of items) {
      const row = element("li");
      row.append(element("strong","","#" + item.number + " " + item.title),
        element("small","muted",states[item.state] || "Entraria em " + item.lane));
      list.append(row);
    }
    root.append(list);
  } else if (entry.triage_preview_failed) {
    root.append(element("p","muted","A prévia falhou. Confira as falhas de sincronização."));
  }
}

function githubTriage(entry) {
  const group = element("details","github-triage");
  group.append(element("summary","","Triagem de issues"));
  const save = (action,label,fields = []) => githubForm("github.triage_" + action,label,
    [hiddenField("integration",entry.id),...fields]);
  group.append(save("settings","Salvar critério de entrada",[
    githubSelect("only_matching","Issues que podem entrar",[
      ["false","Todas as issues"],["true","Somente issues com regras correspondentes"]
    ],String(entry.triage_only_matching))
  ]));
  if (entry.triage_rules.length) {
    const rules = element("ol","triage-rules");
    for (const rule of entry.triage_rules) {
      const row = element("li");
      const lane = $$(".lane").find(item => item.dataset.lane === rule.lane);
      const name = lane ? $("h2",lane).textContent : "Coluna indisponível";
      row.append(element("span","",rule.label + " → " + name),
        save("remove","Remover regra",[hiddenField("rule",rule.id)]));
      rules.append(row);
    }
    group.append(rules);
  }
  const lanes = $$(".lane").filter(lane => lane.dataset.completes === "false" && !entry.done.includes(lane.dataset.lane))
    .map(lane => [lane.dataset.lane,$("h2",lane).textContent]);
  if (lanes.length) {
    group.append(save("rule","Salvar regra",[
      githubAccountInput("Etiqueta exata no GitHub",{name:"label",maxLength:50,required:true}),
      githubSelect("lane","Coluna de destino",lanes)
    ]));
  }
  if (entry.status === "active") group.append(save("preview","Prévia das 25 mais recentes"));
  const preview = element("div","triage-preview");
  preview.dataset.triagePreview = entry.id;
  preview.setAttribute("aria-live","polite");
  renderTriagePreview(preview,entry);
  group.append(preview);
  return group;
}

function pollGithubPreviews(dialog, request) {
  setTimeout(async () => {
    if (!dialog.open || request !== githubSettingsRequest) return;
    try {
      const data = await readPage("/github","");
      if (!data || !dialog.open || request !== githubSettingsRequest) return;
      for (const root of $$("[data-triage-preview]",dialog)) {
        const entry = data.integrations.find(item => item.id === root.dataset.triagePreview);
        if (entry) renderTriagePreview(root,entry);
      }
      if (data.integrations.some(entry => entry.triage_pending)) pollGithubPreviews(dialog,request);
    } catch (error) { $("#github-settings-status").textContent = error.message; }
  },2000);
}

async function githubSettings(expanded = "") {
  const dialog = $("#github-settings");
  const request = ++githubSettingsRequest;
  const root = $("#github-settings-content");
  const status = $("#github-settings-status");
  status.textContent = "Carregando…";
  root.replaceChildren();
  try {
    const data = await readPage("/github","");
    if (!data || !dialog.open || request !== githubSettingsRequest) return;
    status.textContent = data.configured
      ? "Disponível para repositórios públicos autorizados para sua conta."
      : "A implantação precisa configurar um GitHub App para sincronizar.";
    const usedNames = new Set(data.integrations.map(entry=>entry.name));
    const available = data.repositories.filter(entry=>!usedNames.has(entry.name));
    if (available.length) {
      const group = element("details","github-settings-group");
      group.append(element("summary","","Conectar repositório"));
      const repositories = githubSelect("repository","Repositório",available.map(r=>[r.key,r.name]));
      group.append(githubForm("github.connect","Conectar repositório",[
        repositories,...githubFields({title:true,description:true,labels:true,state:true})
      ]));
      root.append(group);
    } else if (!data.integrations.length) {
      root.append(element("p","muted","Solicite acesso a um repositório ao administrador do Kanbeam."));
    }
    for (const entry of data.integrations) {
      const group = element("details","github-settings-group");
      group.open = entry.id === expanded;
      const heading = element("summary");
      heading.append(element("strong","",entry.name),
        element("small","muted",githubStatus[entry.status]));
      group.append(heading);
      group.append(element("p","muted", entry.linked_count
        ? entry.linked_count + (entry.linked_count === 1 ? " issue vinculada ao quadro." : " issues vinculadas ao quadro.")
        : entry.status === "active" ? "Acesso confirmado. Faça uma prévia ou importe a primeira issue."
          : "A verificação de acesso libera a importação de issues."));
      group.append(githubForm("github.configure","Salvar configuração",[
        hiddenField("integration",entry.id),...githubFields(entry)
      ]));
      const triage = githubTriage(entry);
      triage.open = entry.id === expanded;
      group.append(triage);
      const controls = element("div","github-actions");
      if (entry.status === "active") {
        controls.append(githubForm("github.import","Importar issues", [hiddenField("integration",entry.id)]));
      }
      const changes = [
        entry.status === "active" || entry.status === "checking" ? ["pause","Pausar integração"] : ["resume","Revalidar acesso"],
        ["remove","Remover integração"]
      ];
      for (const [action,label] of changes) {
        controls.append(githubForm("github."+action,label,[hiddenField("integration",entry.id)]));
      }
      group.append(controls);
      root.append(group);
    }
    if (data.failures.length) {
      const failures = element("section","github-settings-group");
      failures.append(element("h3","","Falhas de sincronização"));
      for (const failure of data.failures) {
        const row = element("div","github-failure");
        row.append(element("p","muted",failure.repository + " · " + failure.error),
          githubForm("github.retry","Tentar novamente",[hiddenField("job",failure.id)]));
        failures.append(row);
      }
      root.append(failures);
    }
    for (const form of $$("form",root)) form.dataset.version = String(data.version);
    if (data.integrations.some(entry => entry.triage_pending)) pollGithubPreviews(dialog,request);
  } catch (error) { status.textContent = error.message; }
}

function hiddenField(name,value) {
  const field = element("input");
  Object.assign(field,{name,value,type:"hidden"});
  return field;
}

const githubAccountApi = "/api/profile/github";

function githubAccountInput(label, options) {
  const field = element("label", "", label);
  const input = element("input");
  Object.assign(input, options);
  field.append(input);
  return field;
}

function githubAccountForm(operation, label, fields = []) {
  const form = element("form");
  form.method = "post";
  form.action = githubAccountApi;
  const submit = element("button", operation === "remove" ? "secondary" : "primary", label);
  submit.type = "submit";
  const error = element("p", "form-error");
  error.setAttribute("role", "alert");
  form.append(hiddenField("operation",operation), ...fields, error, submit);
  return form;
}

async function githubAccount(message = "") {
  const dialog = $("#github-account");
  const root = $("#github-account-content");
  const status = $("#github-account-status");
  const request = ++githubAccountRequest;
  status.textContent = "Carregando…";
  root.replaceChildren();
  try {
    const response = await fetch(githubAccountApi);
    if (!response.ok) throw new Error("Não foi possível carregar a configuração do GitHub.");
    const data = await response.json();
    if (!dialog.open || request !== githubAccountRequest) return;
    status.textContent = message || (data.enabled ? "" : "O GitHub pessoal está indisponível nesta implantação.");
    if (data.enabled) {
      const create = element("a", "", "Criar GitHub App");
      const registration = new URL("https://github.com/settings/apps/new");
      registration.searchParams.set("issues","write");
      registration.searchParams.set("public","false");
      registration.searchParams.set("webhook_active","true");
      if (data.webhook.startsWith("https://")) registration.searchParams.set("webhook_url",data.webhook);
      for (const event of ["issues","label","repository"]) registration.searchParams.append("events[]",event);
      create.href = registration.href;
      create.target = "_blank";
      create.rel = "noopener noreferrer";
      root.append(githubAccountInput("URL do webhook", {value:data.webhook, readOnly:true}));
      if (!data.webhook.startsWith("https://")) {
        root.append(element("p", "muted", "Para receber eventos do GitHub, configure uma URL pública HTTPS para o webhook."));
      }
      const steps = element("ol","github-setup-steps");
      const register = element("li");
      register.append(create," e configure o secret do webhook no GitHub.");
      steps.append(register,
        element("li","","Instale o App nos repositórios públicos desejados e gere uma chave privada."),
        element("li","","Informe os dados da instalação abaixo. Depois, conecte o repositório em Opções → Integrações do quadro."));
      root.append(steps);
      const setup = element("details", "github-settings-group");
      setup.open = !data.installation;
      setup.append(element("summary", "", data.installation ? "Atualizar credenciais do App" : "Vincular GitHub App"),
        githubAccountForm("save", "Verificar e salvar", [
          githubAccountInput("App ID", {name:"app", inputMode:"numeric", pattern:"[0-9]+", required:true}),
          githubAccountInput("Installation ID", {name:"installation", inputMode:"numeric", pattern:"[0-9]+",
            value:data.installation || "", readOnly:!!data.installation, required:true}),
          githubAccountInput("Chave privada do App (.pem)", {name:"pem", type:"file", accept:".pem", required:true}),
          githubAccountInput("Secret do webhook", {name:"secret", type:"password", minLength:32, maxLength:256,
            autocomplete:"off", required:true}),
          githubAccountInput("Repositório (dono/nome)", {name:"repository", value:data.repositories[0] || "",
            maxLength:201, required:true})
        ]));
      root.append(setup);
    }
    if (data.installation) {
      const repositories = element("ul");
      for (const name of data.repositories) repositories.append(element("li", "", name));
      root.append(element("h3", "", "Repositórios autorizados"), repositories);
      if (data.enabled) root.append(githubAccountForm("add", "Autorizar repositório", [
        githubAccountInput("Repositório (dono/nome)", {name:"repository", maxLength:201, required:true})
      ]));
      root.append(githubAccountForm("remove", "Remover App"));
    }
  } catch (error) {
    if (request === githubAccountRequest) status.textContent = error.message;
  }
}

async function saveGithubAccount(form) {
  const submit = $("button[type=submit]", form);
  if (submit.disabled) return;
  const fields = new FormData(form);
  const operation = fields.get("operation");
  if (operation === "remove" && !window.confirm("Remover as credenciais e os repositórios autorizados deste App?")) return;
  const error = $(".form-error", form);
  error.textContent = "";
  submit.disabled = true;
  form.setAttribute("aria-busy", "true");
  try {
    const pem = fields.get("pem");
    if (pem) {
      if (pem.size > 16_384) {
        error.textContent = "Escolha um arquivo PEM de até 16 KB.";
        return;
      }
      fields.set("pem", await pem.text());
    }
    await post(githubAccountApi, new URLSearchParams(fields));
    form.reset();
    if ($("#github-account").open) {
      await githubAccount(operation === "remove" ? "GitHub App removido." : "Configuração do GitHub salva.");
    }
  } catch (failure) {
    error.textContent = failure.status ? failure.message : "Não foi possível salvar. Tente novamente.";
  } finally {
    submit.disabled = false;
    form.removeAttribute("aria-busy");
  }
}

function githubSelect(name,label,options,selected = "") {
  const field = element("label","",label);
  const select = element("select");
  select.name = name;
  select.required = true;
  for (const [id,title] of options) select.add(new Option(title,id));
  if (selected) select.value = selected;
  field.append(select);
  return field;
}

function githubChecks(title,options) {
  const list = element("fieldset","github-checks");
  list.append(element("legend","",title));
  for (const [name,value,label,checked] of options) {
    const row = element("label","label-row");
    const input = element("input");
    Object.assign(input,{name,value,type:"checkbox",checked});
    row.append(input,label);
    list.append(row);
  }
  return list;
}

function githubFields(settings) {
  const lanes = $$(".lane").map(lane=>[lane.dataset.lane,$("h2",lane).textContent,lane.dataset.completes === "true"]);
  return [
    githubSelect("new","Coluna de entrada",lanes,settings.new_lane),
    githubSelect("reopen","Coluna para issues reabertas",lanes,settings.reopen_lane),
    githubChecks("Colunas que concluem issues",
      lanes.map(([id,name,completed])=>["done-lane",id,name,settings.done?.includes(id) ?? completed])),
    githubChecks("Campos sincronizados",[
      ["title","true","Título",settings.title],["description","true","Descrição",settings.description],
      ["labels","true","Etiquetas",settings.labels],["state","true","Fechamento e reabertura",settings.state],
      ["assignees","true","Responsável do GitHub",settings.assignees]
    ]),
  ];
}

function githubForm(action,label,fields) {
  const form = element("form");
  form.action = boardApi();
  form.method = "post";
  form.dataset.version = String(revision());
  const submit = element("button",action === "github.connect" || action === "github.configure" ? "primary" : "secondary",label);
  submit.type = "submit";
  const error = element("p","form-error");
  error.setAttribute("role","alert");
  form.append(hiddenField("action",action),...fields,error,submit);
  return form;
}

async function taskGithub(card,dialog) {
  const pane = $("#task-github");
  const output = $(".github-task-status",pane);
  const form = $(".github-create",pane);
  output.replaceChildren();
  pane.hidden = true;
  if (form) form.hidden = true;
  if (!card) return;
  const status = card.dataset.githubStatus;
  const issue = readGithubIssue({repository:card.dataset.githubRepo,number:card.dataset.githubNumber,status});
  if (issue) {
    pane.hidden = false;
    output.append(issue);
  } else if (["pending","leased","failed"].includes(status)) {
    pane.hidden = false;
    output.textContent = status === "failed" ? "Falha ao criar a issue. Consulte Integrações." : "Criação da issue pendente.";
  } else if (form && !card.dataset.archived) {
    try {
      const settings = await readPage("/github","");
      if (!settings || !dialog.open || card !== editingCard) return;
      const entries = settings.integrations.filter(entry=>entry.status === "active");
      const select = $("select",form);
      select.replaceChildren(...entries.map(entry=>new Option(entry.name,entry.id)));
      pane.hidden = !entries.length;
      form.hidden = !entries.length;
      form.open = false;
    } catch (error) { announce(error.message); }
  }
}

function openDialog(id, trigger, task = null) {
  const dialog = document.getElementById(id);
  if (!dialog) return;
  const lane = trigger?.closest(".lane");
  const card = task ? cardElement(task) : null;
  for (const form of $$("form", dialog)) {
    form.reset();
    delete form.dataset.retryKey;
    delete form.dataset.conflict;
    form.dataset.version = String(task?.version ?? revision());
    const error = $(".form-error", form);
    if (error) error.textContent = "";
  }
  if (id === "task") {
    editingCard = card;
    taskBaseline = task ? taskFieldsFor(task) : null;
    pendingTaskConflicts.clear();
    const edit = $("form", dialog);
    const archived = Boolean(task?.archived);
    const readOnly = (task?.role || board().dataset.role) === "viewer" || archived;
    const laneId = task?.lane || lane?.dataset.lane;
    setField(edit, "action", card ? "task.edit" : "task.create");
    setField(edit, "lane", laneId);
    if (task) {
      taskAssigneeOptions(edit.elements.assignee, task.people, task.assignee);
      for (const [name,value] of Object.entries(taskBaseline)) setField(edit,name,value);
    }
    $("h2",dialog).textContent = archived ? "Tarefa arquivada"
      : card ? (readOnly ? "Detalhes da tarefa" : "Editar tarefa") : "Criar tarefa";
    $("#task-conflict").hidden = true;
    $("#task-conflict").replaceChildren();
    $("#task-extra-status").textContent = "";
    $("#task-checklist").open = false;
    $("#task-comments").open = false;
    const share = $("#task-share");
    share.hidden = !task;
    $(".task-restore-link",share)?.remove();
    if (task) {
      $("#task-link").href = taskHref(board().dataset.id,task.id);
      if (archived && task.role !== "viewer") {
        const restore = taskCommand("task.restore","Restaurar tarefa",[],task.id,task.version);
        restore.classList.add("task-restore-link");
        share.append(restore);
      }
    }
    const extras = $(".existing-task",dialog);
    if (extras) extras.hidden = !card || readOnly;
    const move = $("#task-move");
    if (move) {
      move.open = false;
      const form = $("form",move);
      if (task) {
        form.elements.lane.replaceChildren(...task.lanes.map(lane => new Option(lane.title,lane.id)));
      }
      updateMovePlacement(form);
    }
    const labels = $(".task-labels",dialog);
    labels.hidden = !card || !$(".label-row",labels);
    labels.open = false;
    const current = (card?.dataset.labels || "").split(",");
    $(".form-error",labels).textContent = "";
    for (const input of $$("input[name=task-label]",labels)) {
      input.checked = current.includes(input.value);
      input.disabled = readOnly;
      delete input.dataset.retryKey;
    }
    for (const control of edit.elements) control.disabled = readOnly;
    $("button[type=submit]",edit).hidden = readOnly;
    if (card) {
      const index = Number(card.dataset.position);
      for (const form of $$("form",dialog)) {
        setField(form,"item",card.dataset.card);
        setField(form,"lane",laneId);
        setField(form,"place",String(index+1));
      }
    }
    taskCollaboration(task);
  }
  if (id === "lane-settings") {
    for (const form of $$("form",dialog)) {
      setField(form,"item",lane.dataset.lane);
      setField(form,"title",$("h2",lane).textContent);
      setField(form,"place",String($$(".lane").indexOf(lane)+1));
      setField(form,"completed",lane.dataset.completes);
      setField(form,"limit",lane.dataset.limit);
      setField(form,"days",lane.dataset.stagnantDays);
    }
  }
  if (id === "label-filter") {
    const query = boardFilters();
    const selected = (query.get("labels") || "").split(",");
    const form = $("#label-filter-form",dialog);
    setField(form,"priority",query.get("priority") || "");
    setField(form,"assignee",query.get("assignee") || "");
    for (const input of $$("input[name=filter-label]",dialog)) input.checked = selected.includes(input.value);
  }
  for (const input of $$("[data-label-search]",dialog)) {
    input.value = "";
    for (const row of $$("[data-label-row]",dialog)) row.hidden = false;
  }
  if (activeDialog() && activeDialog() !== dialog) closeDialog(activeDialog());
  dialog.showModal();
  ($("input:not([type=hidden]):not(:disabled)",dialog) || $("button",dialog))?.focus();
  if (id === "archive") showArchive();
  if (id === "github-settings") githubSettings();
  if (id === "github-account") githubAccount();
  if (id === "task") taskGithub(card,dialog);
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
    closeDialog(button.closest("dialog"));
  } else if (button.matches("[data-page-next],[data-page-back]")) {
    turnLanePage(button);
  } else if (button.hasAttribute("data-archive-next")) {
    showArchive([...archivePages,nextArchive]);
  } else if (button.hasAttribute("data-archive-back")) {
    showArchive(archivePages.slice(0,-1));
  } else if (button.dataset.restore) {
    restoreTask(button);
  } else if (button.dataset.quickMove) {
    showTask(button.dataset.quickMove,button,true);
  } else if (button.hasAttribute("data-copy-task")) {
    if (navigator.clipboard) {
      navigator.clipboard.writeText($("#task-link").href).then(() => announce("Link copiado."),
        () => announce("Use o link da tarefa para copiar o endereço."));
    } else announce("Use o link da tarefa para copiar o endereço.");
  } else if (button.dataset.commentsMore) {
    moreTaskComments(button);
  } else if (button.hasAttribute("data-clear-labels")) {
    applyBoardFilters({labels:"",priority:"",assignee:""});
  } else if (button.dataset.open) {
    openDialog(button.dataset.open, button);
  } else if (button.dataset.card) {
    showTask(button.dataset.card,button);
  }
});

document.addEventListener("input", event => {
  if (!event.target.hasAttribute("data-label-search")) return;
  const area = event.target.closest("details,dialog");
  const term = event.target.value.trim().toLocaleLowerCase();
  for (const row of $$("[data-label-row]",area)) {
    row.hidden = !($("summary",row) || row).textContent.toLocaleLowerCase().includes(term);
  }
});

document.addEventListener("change", async event => {
  const input = event.target;
  if (input.matches("#task-move select[name=placement]")) updateMovePlacement(input.form);
  if (!input.matches("input[name=task-label]") || !editingCard || labelBusy) return;
  const dialog = $("#task");
  const labels = $(".task-labels",dialog);
  const action = input.checked ? "task.label_add" : "task.label_remove";
  const version = $("form",dialog).dataset.version;
  const item = editingCard.dataset.card;
  const signature = version + action;
  if (input.dataset.signature !== signature) delete input.dataset.retryKey;
  input.dataset.signature = signature;
  const key = input.dataset.retryKey ||= crypto.randomUUID();
  const output = $(".form-error",labels);
  output.textContent = "";
  labelBusy = true;
  labels.inert = true;
  try {
    const result = await post(boardApi(),new URLSearchParams({action,item,label:input.value,version,key}));
    delete input.dataset.retryKey;
    desiredVersion = Math.max(desiredVersion,result.version);
    for (const form of $$("form",dialog)) form.dataset.version = result.version;
    editingCard.dataset.labels = $$("input[name=task-label]:checked",labels).map(el=>el.value).join(",");
    refresh();
  } catch (error) {
    input.checked = !input.checked;
    output.textContent = error.message;
    if (error.status === 409) refreshAgain = true;
  } finally {
    labels.inert = false;
    labelBusy = false;
    if (dialog.open) input.focus();
  }
});
document.addEventListener("close", event => {
  // Fallback for browser-native closure. Ignore stale events from replaced dialogs.
  if (event.target.id === "task" && event.target === $("#task") && !event.target.open) {
    clearTaskLink();
  }
  if (event.target.id === "github-account" && !event.target.open) {
    githubAccountRequest++;
    $("#github-account-content").replaceChildren();
  }
  if (refreshAgain || desiredVersion > revision()) refresh(true);
}, true);
document.addEventListener("keydown", event => {
  const dialog = activeDialog();
  if (event.key === "Escape" && dialog) {
    event.preventDefault();
    closeDialog(dialog);
    return;
  }
  if (event.key.toLowerCase() !== "n" || event.ctrlKey || event.altKey || event.metaKey || activeDialog()
      || event.target.closest("input,textarea,select,[contenteditable]")) return;
  const trigger = $(".add-task");
  if (trigger) { event.preventDefault(); openDialog("task", trigger); }
});

document.addEventListener("submit", async event => {
  const form = event.target;
  event.preventDefault();
  if (form.getAttribute("action") === githubAccountApi) { saveGithubAccount(form); return; }
  if (form.id === "archive-search") { showArchive(); return; }
  if (form.id === "task-search") { applyBoardFilters({q:form.elements.q.value.trim()}); return; }
  if (form.id === "label-filter-form") {
    const data = new FormData(form);
    applyBoardFilters({labels:data.getAll("filter-label").join(","),
      priority:data.get("priority"),assignee:data.get("assignee")});
    return;
  }
  const submit = $("button[type=submit]",form);
  if (submit.disabled) return;
  const data = new URLSearchParams(new FormData(form));
  const action = data.get("action") || "";
  const taskExtra = action === "task.comment" || action.startsWith("checklist.");
  if (action === "task.comment") {
    data.set("mentions",data.getAll("mention").join(","));
    data.delete("mention");
  }
  if (action === "github.remove" && !window.confirm("Remover esta integração e seus vínculos com issues?")) return;
  if (action === "github.connect" || action === "github.configure") {
    data.set("done",data.getAll("done-lane").join(","));
    data.delete("done-lane");
  }
  if (action.endsWith(".delete") || action === "member.remove") {
    const messages = {"board.delete":"Excluir o quadro com todas as tarefas e o histórico?",
      "lane.delete":"Excluir esta coluna vazia?", "task.delete":"Excluir esta tarefa?", "member.remove":"Remover o acesso deste participante?",
      "label.delete":"Excluir a etiqueta de todas as tarefas deste quadro?"};
    if (!window.confirm(messages[action])) return;
  }
  if (action === "checklist.template_delete" && !window.confirm("Excluir este modelo de checklist do quadro?")) return;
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
    } else if (action.startsWith("github.triage_")) {
      desiredVersion = Math.max(desiredVersion,result.version);
      await githubSettings(data.get("integration"));
    } else if (taskExtra) {
      const dialog = $("#task");
      if (dialog.open && editingCard?.dataset.card === data.get("item")) {
        syncTaskVersion(dialog,result.version);
        form.reset();
        const task = await taskDetails(data.get("item")).catch(() => null);
        if (!task) {
          $("#task-extra-status").textContent = "Alteração salva. Reabra a tarefa para atualizar.";
          return;
        }
        if (dialog.open && editingCard?.dataset.card === task.id) {
          if (task.version !== result.version || task.archived || task.role === "viewer") {
            reconcileTaskDraft($("form",dialog),task);
          }
          taskCollaboration(task,true);
          $("#task-extra-status").textContent = action === "task.comment" ? "Comentário publicado." : "Checklist atualizada.";
        }
      }
    } else {
      closeDialog(form.closest("dialog"));
      desiredVersion = Math.max(desiredVersion, result.version);
      await refresh(true);
      announce(["github.connect","github.resume","github.import","github.retry","github.create_issue"].includes(action)
        ? "Solicitação salva. A sincronização está pendente." : "Alteração salva.");
    }
  } catch (failure) {
    error.textContent = failure.status ? failure.message : "Conexão interrompida. Tente salvar novamente.";
    if (failure.status === 409) {
      refreshAgain = true;
      if (action === "task.edit" && taskBaseline) {
        try {
          const task = await taskDetails(data.get("item"));
          if (form.closest("dialog")?.open && editingCard?.dataset.card === task.id) {
            reconcileTaskDraft(form,task);
            error.textContent = "";
          }
        } catch (error) { announce(error.message); }
      } else {
        error.textContent += " Feche esta janela e abra a tarefa ou opção novamente.";
      }
    }
  } finally {
    submit.disabled = form.dataset.conflict === "true";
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
  const source = card.closest(".lane");
  clearDrop();
  dragged = null;
  if (card === before) return;
  const same = source === lane;
  const previousPosition = Number(card.dataset.position);
  const position = before
    ? Number(before.dataset.position) - (same && previousPosition < Number(before.dataset.position) ? 1 : 0)
    : Number(lane.dataset.total) - (same ? 1 : 0);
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
tintLabels();
hydrateTaskSearch();
setupTaskHub();
const linkedTask = new URLSearchParams(location.search).get("task");
if (linkedTask && board()) showTask(linkedTask);
connect();
