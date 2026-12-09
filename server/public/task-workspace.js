const taskFields = {
  title:"Título", description:"Descrição", priority:"Prioridade", assignee:"Responsável",
  due_date:"Prazo", blocked_reason:"Motivo do bloqueio"
};
let taskBaseline = null;
let pendingTaskConflicts = new Set();
let taskOpenRequest = 0;
let commentsCursor = null;

function taskHref(boardId, taskId) {
  return "/b/" + encodeURIComponent(boardId) + "?task=" + encodeURIComponent(taskId);
}

async function taskDetails(item, before = "") {
  const query = before ? "?before=" + encodeURIComponent(before) : "";
  const reply = await fetch(boardApi() + "/tasks/" + encodeURIComponent(item) + query, {cache:"no-store"});
  if (!reply.ok) {
    const reason = reply.status === 404 ? "Esta tarefa não está disponível." : "Não foi possível carregar a tarefa.";
    throw new Error(reason);
  }
  return reply.json();
}

async function showTask(item, trigger, move = false) {
  const request = ++taskOpenRequest;
  trigger?.setAttribute("aria-busy","true");
  try {
    const task = await taskDetails(item);
    if (request !== taskOpenRequest) return;
    openDialog("task", trigger, task);
    const url = new URL(location.href);
    url.searchParams.set("task", item);
    history.replaceState(null, "", url);
    if (move && task.role !== "viewer" && !task.archived) {
      const details = $("#task-move");
      if (details) {
        details.open = true;
        const form = $("form",details);
        setField(form,"placement","bottom");
        updateMovePlacement(form);
        form.elements.lane.focus();
      }
    }
  } catch (error) {
    if (request === taskOpenRequest) announce(error.message);
  } finally { trigger?.removeAttribute("aria-busy"); }
}

function formatDay(value) {
  return value.split("-").reverse().join("/");
}

function localDate(date = new Date()) {
  return [String(date.getFullYear()).padStart(4,"0"), String(date.getMonth()+1).padStart(2,"0"),
    String(date.getDate()).padStart(2,"0")].join("-");
}

function dueIndicator(label) {
  const day = label.dataset.due;
  const date = formatDay(day);
  if (label.dataset.completed === "true") {
    label.textContent = "Prazo " + date;
  } else if (day < localDate()) {
    label.textContent = "Atrasada · " + date;
    label.classList.add("attention");
  } else {
    label.textContent = day === localDate() ? "Vence hoje" : "Prazo " + date;
  }
}

function taskIndicators(task) {
  const bin = element("span","task-indicators");
  if (task.due_date) {
    const date = element("small","task-indicator");
    date.dataset.due = task.due_date;
    date.dataset.completed = String(Boolean(task.completed));
    dueIndicator(date);
    bin.append(date);
  }
  if (task.blocked_reason) {
    const blocked = element("small","task-indicator attention","Bloqueada");
    blocked.title = task.blocked_reason;
    bin.append(blocked);
  }
  if (task.stagnant) bin.append(element("small","task-indicator attention","Parada"));
  if (task.checklist_total) {
    bin.append(element("small","task-indicator",task.checklist_done + " de " + task.checklist_total + " itens"));
  }
  return bin;
}

function hydrateTaskSearch() {
  const form = $("#task-search");
  if (!form) return;
  const query = boardFilters();
  form.elements.q.value = query.get("q") || "";
  $("#task-search-clear").hidden = !query.size;
  for (const date of $$("[data-due]",board())) dueIndicator(date);
}

function updateMovePlacement(form) {
  const exact = form.elements.placement.value === "exact";
  form.elements.place.disabled = !exact;
  form.elements.place.closest("label").hidden = !exact;
}

function taskFieldsFor(task) {
  return Object.fromEntries(Object.keys(taskFields).map(name => [name,task[name] ?? ""]));
}

function syncTaskVersion(dialog, version) {
  for (const form of $$("form",dialog)) form.dataset.version = String(version);
  desiredVersion = Math.max(desiredVersion,version);
}

function taskAssigneeOptions(field, people, selected) {
  field.replaceChildren(new Option("Sem responsável",""), ...people.map(person => new Option(person.name,person.id)));
  if (selected && !people.some(person => person.id === selected)) {
    field.add(new Option("Participante removido",selected));
  }
  field.value = selected;
}

function reconcileTaskDraft(form, task) {
  const dialog = $("#task");
  const panel = $("#task-conflict");
  const latest = taskFieldsFor(task);
  if (task.archived || task.role === "viewer") {
    panel.replaceChildren(element("p","attention",task.archived
      ? "A tarefa foi arquivada. Seu rascunho continua disponível nesta janela."
      : "A permissão de edição mudou. Seu rascunho continua disponível nesta janela."));
    panel.hidden = false;
    form.dataset.conflict = "true";
    $("button[type=submit]",form).disabled = true;
    return;
  }
  syncTaskVersion(dialog,task.version);
  const assignee = form.elements.assignee;
  taskAssigneeOptions(assignee,task.people,assignee.value);
  const fields = [];
  for (const [name,title] of Object.entries(taskFields)) {
    const field = form.elements.namedItem(name);
    const draft = field.value;
    if (draft === taskBaseline[name]) {
      field.value = latest[name];
    } else if ((pendingTaskConflicts.has(name) || latest[name] !== taskBaseline[name]) && latest[name] !== draft) {
      fields.push({name,title,field});
    }
  }
  taskBaseline = latest;
  pendingTaskConflicts = new Set(fields.map(({name}) => name));
  panel.replaceChildren();
  delete form.dataset.conflict;
  if (fields.length) {
    form.dataset.conflict = "true";
    panel.append(element("p","","Outra edição mudou os campos abaixo. Escolha o que manter."));
    const picks = fields.map(({name,title,field}) => {
      const label = element("label","task-conflict-choice");
      const selected = element("select");
      const current = field instanceof HTMLSelectElement
        ? Array.from(field.options).find(option => option.value === latest[name])?.textContent : latest[name];
      if (name !== "assignee" || !field.value || task.people.some(person => person.id === field.value)) {
        selected.add(new Option("Manter meu rascunho","draft"));
      }
      selected.add(new Option("Usar versão atual","current"));
      label.append(title,selected,element("span","task-conflict-current","Versão atual: " + (current || "Em branco")));
      panel.append(label);
      return {name,selected};
    });
    const apply = element("button","secondary","Aplicar escolhas");
    apply.type = "button";
    apply.addEventListener("click", () => {
      for (const {name,selected} of picks) {
        if (selected.value === "current") setField(form,name,latest[name]);
      }
      pendingTaskConflicts.clear();
      taskAssigneeOptions(assignee,task.people,assignee.value);
      delete form.dataset.conflict;
      $("button[type=submit]",form).disabled = false;
      panel.replaceChildren(element("p","","Escolhas aplicadas. Revise os campos e salve a tarefa."));
      $("button[type=submit]",form).focus();
    });
    panel.append(apply);
  } else {
    panel.append(element("p","","Versão atual carregada. Seu rascunho está disponível para salvar."));
  }
  panel.hidden = false;
}

function taskCommand(action, label, fields, item, version) {
  const form = element("form","task-command");
  form.action = boardApi();
  form.method = "post";
  form.dataset.version = String(version);
  form.append(hiddenField("action",action),hiddenField("item",item),...fields);
  const error = element("p","form-error");
  error.setAttribute("role","alert");
  const button = element("button","secondary",label);
  button.type = "submit";
  form.append(button,error);
  return form;
}

function taskInput(label, name, value, maxLength, multiline = false) {
  const field = element(multiline ? "textarea" : "input");
  if (multiline) field.rows = 3;
  field.name = name;
  field.value = value;
  field.maxLength = maxLength;
  field.required = true;
  const control = element("label");
  control.append(label,field);
  return control;
}

function commentRow(comment) {
  const row = element("li","task-comment");
  const date = new Date(comment.created_at).toLocaleString("pt-BR",{dateStyle:"short",timeStyle:"short"});
  row.append(element("strong","",comment.author),element("small","muted",date),
    element("p","comment-body",comment.body));
  if (comment.mentions.length) row.append(element("small","muted",
    comment.mentions.map(name => "@" + name).join(", ")));
  return row;
}

function taskCollaboration(task, preserveDrafts = false) {
  const area = $("#task-collaboration");
  area.hidden = !task;
  if (!task) return;
  const writer = task.role !== "viewer" && !task.archived;
  const checklist = $("#task-checklist-content");
  const comments = $("#task-comments-content");
  const templatesOpen = preserveDrafts && $(".checklist-templates",checklist)?.open;
  const mentionOpen = preserveDrafts && $(".mention-options",comments)?.open;
  const itemsDraft = preserveDrafts ? $("[name=items]",checklist)?.value || "" : "";
  const commentDraft = preserveDrafts ? $("[name=body]",comments)?.value || "" : "";
  const mentionDraft = preserveDrafts
    ? $$("[name=mention]:checked",comments).map(member => member.value) : [];
  const cmd = (action,label,fields) => taskCommand(action,label,fields,task.id,task.version);
  $("#task-checklist-title").textContent = task.checklist.length
    ? "Checklist · " + task.checklist_done + " de " + task.checklist_total + " itens" : "Checklist";
  checklist.replaceChildren();
  if (task.checklist.length) {
    const list = element("ul","checklist-items");
    for (const item of task.checklist) {
      const row = element("li","checklist-item");
      const text = element("span",item.done ? "checklist-done" : "",item.title);
      if (writer) {
        const toggle = cmd("checklist.toggle",item.done ? "Reabrir" : "Concluir",
          [hiddenField("entry",item.id),hiddenField("done",String(!item.done))]);
        $("button",toggle).setAttribute("aria-label",(item.done ? "Reabrir " : "Concluir ") + item.title);
        const options = element("details","checklist-options");
        options.append(element("summary","","Editar"), cmd("checklist.edit","Salvar item",
          [hiddenField("entry",item.id),taskInput("Nome do item","title",item.title,200)]),
          cmd("checklist.remove","Remover item",[hiddenField("entry",item.id)]));
        row.append(text,toggle,options);
      } else row.append(text,element("small","muted",item.done ? "Concluído" : "Pendente"));
      list.append(row);
    }
    checklist.append(list);
  } else checklist.append(element("p","muted","Checklist vazia."));
  if (writer) {
    checklist.append(cmd("checklist.add","Adicionar itens",
      [taskInput("Itens (um por linha)","items",itemsDraft,20200,true)]));
    const templates = element("details","checklist-templates");
    templates.open = Boolean(templatesOpen);
    templates.append(element("summary","","Modelos de checklist"));
    if (task.checklist.length) templates.append(cmd("checklist.template_save","Salvar como modelo",
      [taskInput("Nome do modelo","title","",100)]));
    if (task.templates.length) {
      const pick = () => githubSelect("entry","Modelo",task.templates.map(t => [t.id,t.title]));
      templates.append(cmd("checklist.apply","Adicionar itens do modelo",[pick()]),
        cmd("checklist.template_delete","Excluir modelo",[pick()]));
    } else templates.append(element("p","muted","Nenhum modelo salvo neste quadro."));
    checklist.append(templates);
  }

  commentsCursor = task.comments_next;
  comments.replaceChildren();
  const list = element("ul","task-comments-list");
  list.append(...task.comments.map(commentRow));
  comments.append(list);
  if (!task.comments.length) comments.append(element("p","muted","Nenhum comentário."));
  if (commentsCursor) {
    const load = element("button","quiet","Comentários anteriores");
    load.type = "button";
    load.dataset.commentsMore = task.id;
    comments.append(load);
  }
  if (writer) {
    const form = cmd("task.comment","Publicar comentário",[taskInput("Comentário","body",commentDraft,4000,true)]);
    const choices = element("details","mention-options");
    choices.open = Boolean(mentionOpen);
    choices.append(element("summary","","Mencionar participantes"));
    for (const member of task.people) {
      const option = element("label","mention-person");
      const input = element("input");
      input.type = "checkbox";
      input.name = "mention";
      input.value = member.id;
      input.checked = mentionDraft.includes(member.id);
      option.append(input,member.name);
      choices.append(option);
    }
    form.insertBefore(choices,$("button[type=submit]",form));
    comments.append(form);
  }
}

async function moreTaskComments(button) {
  button.disabled = true;
  try {
    const task = await taskDetails(button.dataset.commentsMore,commentsCursor);
    if (!button.isConnected || !$("#task").open) return;
    $(".task-comments-list").append(...task.comments.map(commentRow));
    commentsCursor = task.comments_next;
    if (!commentsCursor) button.remove();
  } catch (error) { announce(error.message); }
  finally { button.disabled = false; }
}

function setupTaskHub() {
  const hub = $("[data-hub]");
  if (!hub) return;
  const inbox = hub.dataset.hub === "notificacoes";
  const filter = $("#notifications-unread");
  const status = $("#hub-status");
  const items = $("#hub-items");
  const more = $("#hub-next");
  let cursor = null;
  let request = 0;
  const groups = new Map();

  function bucket(date) {
    if (!date) return "Sem prazo";
    const now = localDate();
    const week = new Date();
    week.setDate(week.getDate()+7);
    if (date < now) return "Atrasadas";
    if (date === now) return "Hoje";
    return date <= localDate(week) ? "Próximos 7 dias" : "Mais adiante";
  }

  function group(title) {
    if (!groups.has(title)) {
      const section = element("section","hub-group");
      if (title) section.append(element("h2","",title));
      const list = element("ul","hub-list");
      section.append(list);
      items.append(section);
      groups.set(title,list);
    }
    return groups.get(title);
  }

  function taskRow(item) {
    const row = element("li","hub-row");
    const main = element("div","hub-row-main");
    const open = element("a","hub-task-link",item.title);
    open.href = taskHref(item.board_id,item.id);
    main.append(open,element("small","muted",item.board_title + " · " + item.lane_title));
    const aside = element("div","hub-row-meta");
    aside.append(element("small","task-indicator",priorityNames[item.priority]));
    if (item.due_date) aside.append(element("small","task-indicator",formatDay(item.due_date)));
    if (item.blocked_reason) {
      const blocked = element("small","task-indicator attention","Bloqueada");
      blocked.title = item.blocked_reason;
      aside.append(blocked);
    }
    row.append(main,aside);
    return row;
  }

  function notificationRow(item) {
    const row = element("li","hub-row");
    const main = element("div","hub-row-main");
    const open = element("a","hub-task-link",item.title);
    open.href = taskHref(item.board_id,item.task_id);
    const action = item.kind === "mention" ? " mencionou você em um comentário" : " atribuiu esta tarefa a você";
    main.append(open,element("small","muted",item.actor + action + " · " + item.board_title));
    const aside = element("div","hub-row-meta");
    aside.append(element("small","muted",new Date(item.created_at).toLocaleDateString("pt-BR")));
    if (!item.read_at) {
      row.classList.add("unread");
      const read = element("button","quiet","Marcar como lida");
      read.type = "button";
      read.setAttribute("aria-label","Marcar como lida: " + item.title);
      read.addEventListener("click", async () => {
        read.disabled = true;
        try {
          await post("/api/notifications/" + encodeURIComponent(item.id) + "/read",new URLSearchParams());
          if (filter.checked) {
            row.remove();
            if (!$(".hub-row",items)) {
              if (cursor) await load(true);
              else status.textContent = "Nenhuma notificação não lida.";
            }
          } else {
            row.classList.remove("unread");
            read.replaceWith(element("small","muted","Lida"));
          }
          announce("Notificação marcada como lida.");
        } catch (error) {
          announce(error.message);
          read.disabled = false;
        }
      });
      aside.append(read);
    } else aside.append(element("small","muted","Lida"));
    row.append(main,aside);
    return row;
  }

  async function load(append = false) {
    const current = ++request;
    const params = new URLSearchParams();
    if (append && cursor) params.set("after",cursor);
    if (filter?.checked) params.set("unread","true");
    more.disabled = true;
    status.textContent = "Carregando…";
    try {
      const path = inbox ? "/api/notifications" : "/api/tasks/mine";
      const reply = await fetch(path + "?" + params,{cache:"no-store"});
      if (reply.status === 401) { location.replace("/"); return; }
      if (!reply.ok) throw new Error("Não foi possível carregar esta página.");
      const page = await reply.json();
      if (current !== request) return;
      if (!append) { items.replaceChildren(); groups.clear(); }
      for (const item of page.items) {
        if (inbox) group("").append(notificationRow(item));
        else group(bucket(item.due_date)).append(taskRow(item));
      }
      cursor = page.next;
      more.hidden = !cursor;
      if ($(".hub-row",items)) status.textContent = "";
      else if (!inbox) status.textContent = "Nenhuma tarefa pendente foi atribuída a você.";
      else status.textContent = filter.checked ? "Nenhuma notificação não lida." : "Você ainda não tem notificações.";
    } catch (error) {
      if (current === request) status.textContent = error.message;
    } finally {
      if (current === request) more.disabled = false;
    }
  }
  more.addEventListener("click", () => load(true));
  filter?.addEventListener("change", () => load());
  load();
}
