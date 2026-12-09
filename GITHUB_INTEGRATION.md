# Configurar a integração com o GitHub

Cada conta do Kanbeam pode vincular uma instalação do seu GitHub App e autorizar vários repositórios públicos dessa instalação. Comece com um repositório de teste com Issues habilitadas. Os participantes do quadro poderão ver as issues importadas e os editores poderão alterar os campos sincronizados das tarefas vinculadas.

## 1. Habilitar a configuração por conta na implantação

Defina `GITHUB_CREDENTIALS_KEY` no ambiente do servidor. Use uma chave aleatória de 32 bytes em hexadecimal e preserve-a nos backups da implantação. `python scripts/local_env.py` já inclui a chave em um `.env` novo. Em um ambiente existente, gere apenas o valor da chave com `python -c "import secrets; print(secrets.token_hex(32))"` e adicione-o à configuração existente.

- **Docker Compose.** Na raiz do repositório, suba com `docker compose up --build -d`. O serviço de migração aplica o esquema e atualiza as permissões da conta de runtime.
- **Gleam direto no Windows.** Com PostgreSQL 17 e o ambiente Python preparados, execute `scripts/migrate.py` e depois `scripts/runtime_role.py` com `DATABASE_URL` da migração e `APP_DB_PASSWORD` da conta de runtime. Inicie `gleam run` em `server/` com o `DATABASE_URL` de runtime, `APP_ORIGIN` e `GITHUB_CREDENTIALS_KEY` no ambiente. O `.env` é lido pelo Compose. Ao iniciar o Gleam direto, exporte as variáveis na sessão do PowerShell. [Desenvolvimento sem contêiner](README.md#desenvolvimento-sem-contêiner).

O GitHub precisa alcançar a URL do webhook por HTTPS. Quando o endereço público do webhook for diferente de `APP_ORIGIN`, configure `GITHUB_WEBHOOK_BASE_URL` com a origem pública. Em desenvolvimento local, encaminhe apenas `POST /webhooks/github/<id-da-conta>` por um proxy que preserve o corpo e os cabeçalhos. O quadro pode continuar disponível em `http://localhost:8000`.

## 2. Criar e conectar seu GitHub App

1. Entre no Kanbeam, abra **Meu perfil → Meu GitHub** e copie a **URL do webhook**.
2. Na conta ou organização do GitHub, crie um GitHub App. Escolha **Only on this account** se a instalação for na mesma conta. Use a URL que o Kanbeam mostrou, mantenha a verificação SSL e defina um secret aleatório exclusivo com pelo menos 32 caracteres. [Criar um GitHub App](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app).
3. Em **Repository permissions**, conceda **Issues: Read and write** e mantenha **Metadata: Read-only**. Em **Subscribe to events**, marque **Issues**, **Label** e **Repository**. [Eventos de webhook](https://docs.github.com/en/webhooks/webhook-events-and-payloads).
4. Anote o **App ID** e gere a chave privada PEM. Em **Install App**, escolha **Only select repositories** e selecione o repositório de teste. O **Installation ID** aparece no endereço da página de configuração da instalação e no campo `installation.id` dos eventos. [Gerenciar chaves privadas](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/managing-private-keys-for-github-apps) · [Instalar seu GitHub App](https://docs.github.com/en/apps/using-github-apps/installing-your-own-github-app).
5. Em **Meu GitHub**, informe o **App ID**, o **Installation ID**, o PEM, o secret e o nome `dono/repositório`. Selecione **Verificar e salvar**. Para acrescentar outro repositório da instalação, use **Autorizar repositório**. Para trocar o PEM ou o secret, use **Atualizar credenciais do App**. Para mudar de instalação, remova suas integrações dos quadros antes de remover o App da conta.

## 3. Conectar um quadro e validar a sincronização

Como proprietário do quadro, abra **Opções → Integrações → Conectar repositório**. Escolha a coluna de entrada, a de reabertura e ao menos uma de conclusão. Habilite título, descrição, etiquetas e fechamento/reabertura para o primeiro teste. Aguarde o estado **Ativa**.

- [ ] Clique em **Importar issues**. Confirme que uma issue existente aparece com o número e o link corretos e que pull requests ficam fora da importação.
- [ ] Crie uma issue pelo GitHub. Confirme que ela chega à coluna de entrada. Edite o título ou adicione uma etiqueta e confira a alteração no quadro.
- [ ] Mova a tarefa para uma coluna de conclusão. Confirme que a issue fecha no GitHub. Mova a tarefa de volta a uma coluna ativa e confirme a reabertura.
- [ ] Feche a issue, arquive a tarefa vinculada e reabra a issue no GitHub. Confirme que a tarefa existente retorna à coluna de reabertura.
- [ ] Abra uma tarefa local e selecione **Criar issue no GitHub**. Confirme que o GitHub recebe uma issue e que a tarefa fica sincronizada.
- [ ] No GitHub App, reenvie uma entrega já processada em **Advanced → Recent deliveries**. Confirme que o quadro mantém um único cartão para a issue. [Consultar entregas do webhook](https://docs.github.com/en/webhooks/testing-and-troubleshooting-webhooks/viewing-webhook-deliveries).

Para sincronizar responsáveis, confirme a identidade da pessoa nos dois sistemas e que ela participa do quadro. Com a conexão de migração, use `python scripts/github_access.py map-identity EMAIL_KANBEAM ID_USUARIO_GITHUB` e habilite **Responsável do GitHub** nas configurações da integração.

### Triar a entrada por etiqueta

Na integração ativa, abra **Triagem de issues**. Cadastre a etiqueta como aparece no GitHub e escolha a coluna. Se várias regras corresponderem, o Kanbeam usa a primeira na lista. Com **Todas as issues**, as demais entram na coluna de entrada padrão. Com **Somente issues com regras correspondentes**, elas aguardam uma etiqueta elegível. Issues já vinculadas continuam sincronizando quando suas etiquetas mudam. Issues fechadas seguem o mapeamento de conclusão quando a sincronização de estado está ativa.

**Prévia das 25 mais recentes** consulta uma amostra do repositório e mostra o destino, vínculos existentes e issues fora das regras. A importação efetiva usa separadamente o botão **Importar issues**.

## Diagnóstico

| Sintoma | O que conferir |
| --- | --- |
| Não é possível salvar o App | Confira se o PEM pertence ao App ID, o App foi instalado no repositório público indicado e tem escrita em Issues. |
| A lista do quadro não mostra o repositório | Autorize o repositório em **Meu GitHub** usando a conta proprietária do quadro. |
| O GitHub registra HTTP 401 na entrega | Confira a URL da conta, o secret da instalação e se o proxy preserva `X-Hub-Signature-256` e o corpo original. |
| A integração fica em **Verificando acesso** ou **Acesso indisponível** | Confira a instalação, as permissões e o estado do repositório no GitHub. Corrija o acesso e use **Revalidar acesso**. |
| A criação ficou com status 460 | Procure a issue no GitHub e use **Tentar novamente** em **Integrações** para que o Kanbeam procure o vínculo pelo marcador da operação. |

A configuração compartilhada anterior ainda usa `/webhooks/github`, `GITHUB_APP_ID`, `GITHUB_APP_KEY_FILE`, `GITHUB_WEBHOOK_SECRET` e concessões de `scripts/github_access.py`. As regras de sincronização estão no [README](README.md#sincronização-e-conflitos).
