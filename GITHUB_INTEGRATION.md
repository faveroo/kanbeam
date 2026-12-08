# Retomar a integração com o GitHub

O código da integração já está no Kanbeam. A validação local cobriu o webhook, a fila e a leitura pública da API. Falta instalar um GitHub App autorizado e testar as escritas no GitHub de ponta a ponta. Comece com um **repositório público de teste**, com Issues habilitadas, e um quadro criado para essa verificação. Os participantes do quadro poderão ver as issues importadas. Editores podem alterar os campos sincronizados das tarefas vinculadas.

## 1. Criar e instalar o GitHub App

1. Em **Settings → Developer settings → GitHub Apps**, escolha **New GitHub App**. Use uma conta ou organização em que você possa instalar o App. Selecione **Only on this account** se a instalação for na mesma conta. [Criar um GitHub App](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app).
2. Em **Repository permissions**, configure **Issues** como **Read and write** e mantenha **Metadata** como **Read-only**. Em **Subscribe to events**, marque **Issues**, **Label** e **Repository**. [Eventos de webhook](https://docs.github.com/en/webhooks/webhook-events-and-payloads).
3. Ative o webhook para `https://SEU-HOST/webhooks/github`. Use um secret único, mantenha a verificação SSL e guarde o valor em um gerenciador de senhas. O GitHub precisa alcançar esse endereço pela internet. Para testar com o Kanbeam no Windows, encaminhe somente `POST /webhooks/github` por um proxy HTTPS que preserve o corpo e os cabeçalhos da entrega. Você pode continuar abrindo o quadro em `http://localhost:8000`. [Webhooks de GitHub Apps](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/using-webhooks-with-github-apps).
4. Na página do App, anote o **App ID** e gere uma chave privada. Guarde o arquivo PEM fora do repositório, com leitura restrita ao usuário que executa o serviço. [Chaves privadas](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/managing-private-keys-for-github-apps).
5. Em **Install App**, escolha **Only select repositories** e selecione apenas o repositório de teste. Anote o **Installation ID**, disponível na configuração da instalação ou no campo `installation.id` da entrega do GitHub. O **Repository ID** aparece em `repository.id` nas entregas de issues e pode ser consultado pelo PowerShell abaixo. [Instalar seu GitHub App](https://docs.github.com/en/apps/using-github-apps/installing-your-own-github-app).

```powershell
$repo = 'DONO/REPOSITORIO'
(Invoke-RestMethod "https://api.github.com/repos/$repo").id
```

## 2. Configurar o Kanbeam e conceder acesso

O processo do Kanbeam precisa receber `GITHUB_APP_ID`, `GITHUB_APP_KEY_FILE` e `GITHUB_WEBHOOK_SECRET` ao iniciar. O arquivo PEM e o secret ficam fora do Git. A concessão exige a conexão de **migração** com o banco. Use a conta de runtime ao iniciar o servidor.

### Windows com a instalação local deste projeto

Os comandos abaixo partem da raiz do repositório e usam o PostgreSQL local em `127.0.0.1:55459`. Se o banco estiver parado, inicie-o primeiro.

```powershell
$local = Join-Path $env:LOCALAPPDATA 'Kanbeam'
& (Join-Path $local 'postgresql-17/bin/pg_ctl.exe') start -D (Join-Path $local 'database') -l (Join-Path $local 'postgres.log') -o '-h 127.0.0.1 -p 55459' -w
```

Prepare o ambiente Python uma vez, caso ainda não tenha uma venv na raiz.

```powershell
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r tests/requirements.txt
```

Aplique as migrações do checkout atual ao banco local.

```powershell
$cfg = ConvertFrom-StringData (Get-Content -Raw -LiteralPath .env)
$migrationPassword = [uri]::EscapeDataString($cfg.POSTGRES_PASSWORD)
$env:DATABASE_URL = "postgresql://kanbeam_migrate:${migrationPassword}@127.0.0.1:55459/kanbeam"
.\.venv\Scripts\python.exe scripts/migrate.py
```

Use a mesma sessão do PowerShell para iniciar o servidor. Se houver uma instância do Kanbeam já atendendo na porta 8000, encerre essa instância primeiro. O PostgreSQL pode continuar rodando.

```powershell
$appPassword = [uri]::EscapeDataString($cfg.APP_DB_PASSWORD)
$env:DATABASE_URL = "postgresql://kanbeam_app:${appPassword}@127.0.0.1:55459/kanbeam"
$env:APP_ORIGIN = 'http://localhost:8000'
$env:BIND_ADDRESS = '127.0.0.1'
$env:PORT = '8000'
$env:GITHUB_APP_ID = Read-Host 'App ID'
$env:GITHUB_APP_KEY_FILE = Read-Host 'Caminho absoluto do PEM'
$webhookSecret = Read-Host 'Secret do webhook' -AsSecureString
$env:GITHUB_WEBHOOK_SECRET = [System.Net.NetworkCredential]::new('', $webhookSecret).Password
Set-Location server
gleam run
```

Entre no Kanbeam com a conta que vai ser proprietária do quadro. Em outro PowerShell na raiz do repositório, use a conexão de migração para conceder acesso. Troque o e-mail, o **Installation ID**, o **Repository ID** e o nome completo do repositório pelos seus valores.

```powershell
$cfg = ConvertFrom-StringData (Get-Content -Raw -LiteralPath .env)
$migrationPassword = [uri]::EscapeDataString($cfg.POSTGRES_PASSWORD)
$env:DATABASE_URL = "postgresql://kanbeam_migrate:${migrationPassword}@127.0.0.1:55459/kanbeam"
.\.venv\Scripts\python.exe scripts/github_access.py grant 'email@exemplo.com' 123456 789012 'DONO/REPOSITORIO'
```

### Docker Compose

Defina as três variáveis no ambiente da implantação. Monte o PEM como somente leitura em um override do Compose e use o caminho **dentro do contêiner** em `GITHUB_APP_KEY_FILE`. Garanta acesso de leitura para o UID `65534`. Suba o projeto com `docker compose up --build -d`. Após a criação da conta no Kanbeam, o serviço `migrate` pode executar a concessão. [Implantação do Kanbeam](README.md#implantar).

```powershell
docker compose run --rm migrate python scripts/github_access.py grant email@exemplo.com 123456 789012 DONO/REPOSITORIO
```

## 3. Conectar o quadro e validar

Abra **Opções → Integrações → Conectar repositório** como proprietário. Escolha uma coluna de entrada, uma de reabertura e pelo menos uma de conclusão. Para o primeiro teste, habilite título, descrição, etiquetas e fechamento/reabertura. Aguarde o estado **Ativa**.

- [ ] Clique em **Importar issues**. Confirme que uma issue existente aparece com o número e o link correto e que um pull request fica fora da importação.
- [ ] Crie uma issue nova pelo GitHub. Confirme que ela aparece na coluna de entrada. Edite o título ou aplique uma etiqueta e verifique a atualização no quadro.
- [ ] No Kanbeam, mova a tarefa vinculada para uma coluna de conclusão. Confirme que a issue fecha no GitHub. Mova de volta para uma coluna ativa e confirme a reabertura.
- [ ] Feche a issue, arquive a tarefa vinculada e reabra a issue no GitHub. Confirme que a mesma tarefa volta à coluna configurada para reabertura.
- [ ] Abra uma tarefa local e use **Criar issue no GitHub**. Confirme que uma única issue aparece no GitHub e que o estado da tarefa muda de pendente para sincronizada.
- [ ] No GitHub App, em **Advanced → Recent deliveries**, reenvie a entrega de uma issue já processada. Confirme que o quadro continua com um único cartão para essa issue. [Consultar entregas do webhook](https://docs.github.com/en/webhooks/testing-and-troubleshooting-webhooks/viewing-webhook-deliveries).

Se for validar responsáveis, confirme a identidade da pessoa nos dois sistemas e que ela participa do quadro. Na mesma sessão e com a mesma conexão usadas para `grant`, execute o script `github_access.py` com `map-identity EMAIL_KANBEAM ID_USUARIO_GITHUB`. Habilite **Responsável do GitHub** nas configurações da integração.

## Onde verificar se algo travar

| Sintoma | O que conferir |
| --- | --- |
| O repositório está ausente da lista | Confirme o e-mail do proprietário, os IDs da concessão e se o comando foi executado no mesmo banco do servidor. |
| A integração fica em **Verificando acesso** | Confira as três variáveis no processo ativo, a leitura do PEM e a instalação do App. Após corrigir a configuração, use **Pausar integração** e depois **Revalidar acesso** para solicitar outra verificação. |
| A entrega registra HTTP 401 | Confira se o App e o servidor usam o mesmo secret e se o proxy entrega o corpo original e o cabeçalho `X-Hub-Signature-256`. |
| A entrega registra HTTP 202 e o quadro continua igual | Confirme a instalação, o repositório e o estado **Ativa**. O 202 confirma o recebimento. A sincronização é assíncrona. Consulte **Falhas de sincronização** nas configurações. |
| A integração está em **Acesso indisponível** | Confira se o repositório continua público, com Issues habilitadas e acesso concedido à instalação. Depois, use **Revalidar acesso**. |
| Uma operação recebeu HTTP 429 do GitHub | Aguarde a liberação da cota. A fila adia as próximas chamadas automaticamente. |
| A criação ficou com status 460 | Abra o repositório e verifique se a issue já existe. Se encontrar a issue criada pela solicitação, use **Tentar novamente** em **Integrações** para que o Kanbeam procure o vínculo pelo marcador da operação. |

No Windows, os logs aparecem no terminal ao executar `gleam run`. No Compose, use `docker compose logs -f app`. Registre os números das issues e IDs de entrega ao concluir o roteiro. Guarde credenciais e corpos de webhook fora dos registros compartilhados. As decisões de sincronização estão no [README](README.md#sincronização-e-conflitos) e os resultados anteriores em [VALIDATION.md](VALIDATION.md#cobertura-da-expansão).
