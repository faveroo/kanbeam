"""Exercise the real UI and optionally save visual review captures."""
import os
import re
import secrets
from pathlib import Path
from uuid import uuid4

from playwright.sync_api import expect, sync_playwright

base = os.environ["APP_ORIGIN"]
captures = Path(os.environ["CAPTURE_DIR"]) if os.getenv("CAPTURE_DIR") else None


def capture(page, name):
    if os.getenv("AXE_PATH"):
        page.evaluate(Path(os.environ["AXE_PATH"]).read_text(encoding="utf-8"))
        result = page.evaluate("""async () => (await axe.run(document, {
          runOnly: {type: 'tag', values: ['wcag2a','wcag2aa','wcag21aa']}
        })).violations.map(v => [v.id, v.nodes.map(node => node.target)])""")
        assert not result, (name, result)
    if captures:
        captures.mkdir(parents=True, exist_ok=True)
        page.evaluate("document.fonts.ready")
        page.screenshot(path=captures / (name + ".png"), animations="disabled")


def feature_flows(page):
    page.set_viewport_size({"width":1440,"height":900})
    for name,color in [("Urgente","#9d4129"),("Revisão","#25775c")]:
        page.get_by_role("button", name="Opções", exact=True).click()
        page.get_by_role("button", name="Gerenciar etiquetas").click()
        labels = page.locator("#labels")
        labels.locator("summary",has_text="Criar etiqueta").click()
        labels.get_by_label("Nome da etiqueta").first.fill(name)
        labels.get_by_label("Cor",exact=True).first.fill(color)
        labels.get_by_role("button",name="Criar etiqueta",exact=True).click()
        expect(labels).not_to_be_visible()
        expect(page.locator("#label-filter .label-chip",has_text=name)).to_have_count(1)
    card = page.locator(".card").first
    title = card.locator(".card-title").text_content()
    assert title
    card.click()
    task = page.locator("#task")
    task.get_by_text("Etiquetas da tarefa",exact=True).click()
    task.get_by_role("checkbox",name="Urgente").check()
    expect(task.locator("form").first).to_have_attribute("data-version", str(int(page.locator("#board").get_attribute("data-version"))+1))
    task.get_by_role("checkbox",name="Revisão").check()
    capture(page,"labels-task")
    page.keyboard.press("Escape")
    expect(card.locator(".label-chip")).to_have_count(2)
    page.get_by_role("button", name="Filtrar por etiquetas").click()
    filters = page.locator("#label-filter")
    filters.get_by_label("Pesquisar etiquetas").fill("Urg")
    expect(filters.get_by_role("checkbox",name="Revisão")).not_to_be_visible()
    filters.get_by_role("checkbox",name="Urgente").check()
    filters.get_by_role("button",name="Aplicar filtro").click()
    expect(page.locator(".card")).to_have_count(1)
    page.get_by_role("button", name="Filtrar por etiquetas").click()
    filters.get_by_role("button",name="Limpar filtro").click()
    expect(page.locator(".card")).to_have_count(6)
    page.locator(".card-title",has_text=title).click()
    task.get_by_role("button",name="Arquivar tarefa").click()
    archive_button = page.get_by_role("button",name="1 arquivada",exact=True)
    expect(archive_button).to_be_visible()
    archive_button.click()
    archive = page.locator("#archive")
    expect(archive.locator("#archive-list strong")).to_have_text(title)
    archive.get_by_label("Pesquisar tarefas").fill(title)
    archive.get_by_role("button",name="Buscar").click()
    capture(page,"archive")
    archive.get_by_role("button",name="Restaurar "+title).click()
    expect(archive.locator("#archive-list li")).to_have_count(0)
    page.keyboard.press("Escape")
    expect(page.locator(".card-title",has_text=title)).to_be_visible()
    page.get_by_role("button",name="Opções",exact=True).click()
    page.get_by_role("button",name="Integrações",exact=True).click()
    expect(page.locator("#github-settings-status")).to_have_text(re.compile(r"GitHub App|repositórios públicos"))
    capture(page,"integrations")
    page.locator("#github-settings").get_by_role("button", name="Meu GitHub").click()
    personal = page.locator("#github-account")
    expect(personal).to_be_visible()
    if os.getenv("KANBEAM_TEST_PERSONAL_GITHUB"):
        expect(personal.get_by_label("URL do webhook")).to_have_value(re.compile(r"/webhooks/github/[a-f0-9-]+$"))
        personal.get_by_label("App ID", exact=True).fill("123")
        personal.get_by_label("Installation ID").fill("456")
        personal.get_by_label("Chave privada do App").set_input_files({
            "name": "fixture.pem", "mimeType": "application/x-pem-file", "buffer": b"invalid PEM",
        })
        personal.get_by_label("Secret do webhook").fill("a" * 32)
        personal.get_by_label("Repositório (dono/nome)").fill("example/public")
        personal.get_by_role("button", name="Verificar e salvar").click()
        expect(personal.get_by_role("alert")).to_contain_text("Confira os dados do App")
        capture(page, "personal-github")
    page.keyboard.press("Escape")
    expect(personal.locator("input[name=secret]")).to_have_count(0)


def run():
    with sync_playwright() as playwright:
        browser = playwright.chromium.launch(executable_path=os.getenv("CHROMIUM_PATH"))
        page = browser.new_page(viewport={"width": 1440, "height": 900})
        errors = []
        page.on("pageerror", lambda error: errors.append(str(error)))
        assert page.goto(base+"/b/unavailable").status == 401
        expect(page.get_by_role("heading", name="Entre no seu espaço")).to_be_visible()
        capture(page, "account")
        page.get_by_role("link", name="Criar conta").click()
        email = uuid4().hex + "@example.test"
        password = secrets.token_urlsafe()
        page.get_by_label("Seu nome").fill("Marina Costa")
        page.get_by_label("E-mail").fill(email)
        page.get_by_label("Senha ·").fill(password)
        page.get_by_role("button", name="Criar conta", exact=True).click()
        expect(page.locator("#recovery-code")).to_have_text(re.compile(r"^[0-9a-f]{64}$"))
        page.get_by_role("link", name="Ir para o login").click()
        page.get_by_label("E-mail").fill(email)
        page.get_by_label("Senha", exact=True).fill(password)
        page.get_by_role("button", name="Entrar", exact=True).click()
        expect(page.get_by_role("heading", name="Meus quadros")).to_be_visible()
        assert page.goto(base+"/b/unavailable").status == 404
        page.get_by_role("link", name="Voltar aos meus quadros").click()
        page.get_by_role("button", name="+ Criar quadro", exact=True).click()
        page.get_by_label("Nome do quadro").fill("Edição de dezembro")
        page.get_by_role("dialog").get_by_role("button",name="Criar quadro",exact=True).click()
        expect(page.locator("#sync")).to_contain_text("online")
        capture(page, "empty")
        tasks = [
            (0,"Conferir créditos das fotografias","Revisar os créditos com a equipe de imagem.","high"),
            (0,"Fechar o índice","Cruzar títulos e páginas da prova final.","medium"),
            (0,"Revisar chamadas da capa","","low"),
            (1,"Editar a entrevista de abertura","Segunda leitura do texto com a repórter.","high"),
            (1,"Consolidar as provas de cor","","medium"),
            (2,"Aprovar o projeto gráfico","Tipografia e margens aprovadas pela direção.","low")
        ]
        for idx, title, description, priority in tasks:
            page.locator(".add-task").nth(idx).click()
            dialog = page.get_by_role("dialog")
            dialog.get_by_label("Título", exact=True).fill(title)
            dialog.get_by_label("Descrição").fill(description)
            dialog.get_by_label("Prioridade").select_option(priority)
            dialog.get_by_role("button",name="Salvar tarefa").click()
            expect(page.locator(".card-title",has_text=title)).to_be_visible()
        page.locator(".card").first.click()
        dialog = page.get_by_role("dialog")
        dialog.get_by_text("Mover tarefa",exact=True).click()
        dialog.get_by_label("Coluna de destino").select_option(label="Em andamento")
        dialog.get_by_role("button",name="Mover",exact=True).click()
        expect(page.locator(".lane").nth(1).locator(".card")).to_have_count(3)
        page.locator(".lane").nth(1).locator(".card").first.drag_to(page.locator(".lane").first.locator(".card").first)
        expect(page.locator(".lane").first.locator(".card")).to_have_count(3)
        page.wait_for_timeout(5600)
        capture(page,"desktop")
        page.set_viewport_size({"width":820,"height":1024})
        capture(page,"tablet")
        page.set_viewport_size({"width":390,"height":844})
        page.get_by_role("button",name="Alternar tema").click()
        page.reload()
        expect(page.locator("html")).to_have_attribute("data-theme","dark")
        expect(page.locator("#sync")).to_contain_text("online")
        capture(page,"mobile")
        assert page.evaluate("document.documentElement.scrollWidth <= window.innerWidth")
        page.get_by_role("button",name="Quadros",exact=True).click()
        expect(page.locator("#sidebar")).to_be_visible()
        page.get_by_role("button",name="Quadros",exact=True).click()
        page.locator(".card").first.click()
        expect(page.get_by_role("dialog")).to_be_visible()
        capture(page,"detail")
        page.keyboard.press("Escape")
        page.context.set_offline(True)
        page.evaluate("socket.close()")
        expect(page.locator("#sync")).to_contain_text("Reconectando")
        capture(page,"offline")
        page.context.set_offline(False)
        expect(page.locator("#sync")).to_contain_text("online",timeout=20000)
        feature_flows(page)
        assert not errors, errors
        print("Browser passed: account, board, tasks, drag, reconnect, labels, filters, archive, restore and integrations.")
        browser.close()


if __name__ == "__main__":
    run()
