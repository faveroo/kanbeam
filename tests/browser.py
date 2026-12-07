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
        assert not errors, errors
        print("Browser passed: account, board, tasks, keyboard move, drag, theme, mobile navigation and reconnect.")
        browser.close()


if __name__ == "__main__":
    run()
