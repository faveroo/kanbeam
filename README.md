# Kanbeam

Quadros Kanban pessoais e compartilhados, com colaboração em tempo real. O servidor usa Gleam e Erlang/OTP, serve a interface Lustre por HTTP e grava os comandos no PostgreSQL antes de confirmar a alteração.

## Iniciar com Docker Compose

Requisitos: Docker com Compose v2 e Python 3 para gerar a configuração local. Na raiz do repositório:

```sh
python scripts/local_env.py
docker compose up --build -d
docker compose ps
```

Abra **http://localhost:8000**. Use esse mesmo endereço durante a sessão. O servidor verifica a origem configurada em `APP_ORIGIN`. A primeira inicialização prepara o PostgreSQL 17, aplica as migrações e cria uma conta de banco limitada para a aplicação. O banco fica em um volume persistente e só é acessível pela rede do Compose. Para parar preservando os dados, use `docker compose down`.

O gerador cria `.env` uma única vez. Para configurar manualmente, copie [.env.example](.env.example) e escolha duas senhas hexadecimais independentes. O Compose usa essas senhas em URLs de conexão.

## Usar o quadro

1. Crie sua conta, guarde o código de recuperação em um gerenciador de senhas e faça login.
2. Em **Meus quadros**, crie um quadro. Ele começa com **A fazer**, **Em andamento** e **Concluído**.
3. Crie uma tarefa com **+ Tarefa**. O atalho **N** abre a criação na primeira coluna. Abra um cartão para editar título, descrição, prioridade e responsável. Arraste para outra posição ou use **Mover tarefa** e informe a posição contando a partir de 1.
4. Em **Participantes**, informe o e-mail de uma conta já cadastrada. Um editor pode alterar tarefas, colunas e o nome do quadro. Um leitor pode consultar os dados. O proprietário administra o acesso e pode excluir o quadro.
5. Consulte **Histórico** para ver as 30 alterações mais recentes. Ao excluir uma coluna, mova ou exclua suas tarefas primeiro. Remover um participante também remove suas atribuições no quadro.

A recuperação de senha usa o código entregue no cadastro. A redefinição revoga as sessões anteriores e emite um novo código. O perfil permite alterar o nome e encerrar a sessão. A preferência de tema é local ao navegador.

## Desenvolvimento sem contêiner

Use Gleam 1.19.2, Erlang/OTP 29, Rebar3, Python 3.12 e PostgreSQL 17. Crie um banco vazio e configure `DATABASE_URL` com uma conexão de migração. Configure `APP_ORIGIN` como `http://127.0.0.1:8000`. No PowerShell, defina as variáveis com `$env:DATABASE_URL` e `$env:APP_ORIGIN`.

```sh
python -m venv .venv
# Ative .venv na sua shell antes de continuar.
python -m pip install -r tests/requirements.txt
python scripts/migrate.py
cd server
gleam run
```

No Windows, o compilador Gleam usa links simbólicos para as pastas `priv` das dependências. Um ambiente com suporte a esses links permite usar os mesmos comandos de build e empacotamento do Linux. Execute o servidor a partir de `server/` para que encontre os recursos estáticos em `public/`.

| Variável | Uso |
| --- | --- |
| `DATABASE_URL` | Conexão PostgreSQL do serviço ou da migração. No runtime, use uma conta com privilégios reduzidos. |
| `APP_ORIGIN` | Origem pública exata, sem barra final. HTTPS em hosts remotos e HTTP em loopback para desenvolvimento. |
| `PORT` | Porta HTTP, padrão 8000. |
| `BIND_ADDRESS` | Interface de escuta, padrão 127.0.0.1. O contêiner configura 0.0.0.0. |

## Verificar

Os testes de integração e o benchmark criam contas e quadros. Execute-os contra um **banco descartável**, com as migrações aplicadas. O teste de recuperação encerra intencionalmente um coordenador. Um relatório de supervisão durante esse teste é esperado.

```sh
cd server
gleam format --check src test
gleam build --warnings-as-errors
gleam test
gleam run -m persisted_room_probe
cd ..
python scripts/audit_dependencies.py
python -m unittest discover -s tests -v
python -m playwright install chromium
python tests/browser.py
python tests/benchmark.py
```

Para os três últimos comandos, mantenha uma instância do Kanbeam em execução no endereço de `APP_ORIGIN`. Para gerar capturas, defina `CAPTURE_DIR`. Para executar as regras WCAG automatizadas nos estados capturados, aponte `AXE_PATH` para o arquivo `axe.min.js` de axe-core 4.11.0. A CI prepara esse arquivo. Um Chromium já instalado pode ser informado em `CHROMIUM_PATH`.

## Arquitetura e operação

O domínio em [server/src/kanbeam/domain](server/src/kanbeam/domain) mantém entidades e identificadores opacos. A camada de comandos valida entradas e usa parâmetros Pog. O PostgreSQL mantém integridade referencial, posições e atribuições. As migrações e os comandos transacionais estão em [db/migrations](db/migrations).

Cada quadro ativo pode ter um processo coordenador supervisionado. Ele serializa comandos e monitora sockets. A fila admite até 64 mensagens na verificação de entrada e os comandos enfileirados expiram. Quadros sem conexões e sem atividade encerram o processo após 60 segundos. As versões e os recibos de idempotência vivem no banco. Um novo processo pode retomar um quadro após falha, inclusive quando o cliente repete um comando cujo retorno perdeu.

O WebSocket verifica origem, sessão e participação e envia versão e contagem de participantes. O navegador busca o estado confirmado por HTTP quando a versão avança, preserva colunas idênticas e adia a atualização de um formulário aberto. Ao perder a conexão, tenta reconectar com espera crescente. O servidor verifica o acesso antes de emitir eventos e também a cada 15 segundos. Uma versão concorrente gera HTTP 409 e o formulário orienta a reabrir a versão atual.

O serviço usa tokens de sessão aleatórios, guarda seus hashes e define cookies HttpOnly e SameSite=Strict, com Secure em HTTPS. O hash de senha usa PBKDF2-HMAC-SHA256 com salt individual e 600 mil iterações. A renderização Lustre escapa o conteúdo e a política CSP limita scripts e recursos à própria origem. O limite de tentativas considera conta e endereço do par TCP. Atrás de proxy, o limite de origem de rede é compartilhado pelas conexões desse proxy.

### Implantar

1. Faça backup do PostgreSQL e confirme que consegue restaurá-lo. Aplique `python scripts/migrate.py` usando uma conta de migração antes de atualizar a aplicação. O runner registra versões e serializa execuções simultâneas.
2. Para uma instalação dedicada, `scripts/runtime_role.py` provisiona a role `kanbeam_app` usando a conexão de migração e a senha em `APP_DB_PASSWORD`. Use essa role na conexão do serviço. Para banco remoto, configure TLS com `sslmode=verify-full` e a cadeia de confiança do provedor.
3. Construa o alvo `app` do Dockerfile ou execute `gleam export erlang-shipment` em `server/`. Distribua o diretório do shipment com `public/` no diretório de trabalho e execute `./entrypoint.sh run` com OTP compatível.
4. Coloque o serviço atrás de um proxy HTTPS com upgrade WebSocket habilitado em `/live/`. Configure a origem externa exata. Mantenha o serviço e o banco em rede privada. O Compose publica HTTP somente em loopback.
5. Monitore `GET /health`, que verifica a migração no banco. Colete stdout/stderr e acompanhe reinícios do supervisor, respostas 409/429/503 e latência HTTP. Configure retenção de backups e valide a aplicação após cada atualização.

A topologia validada usa **uma instância BEAM**. A sincronização imediata e a presença entre múltiplas réplicas independentes exigem distribuição de eventos entre elas. O histórico e os recibos permanecem no PostgreSQL durante a vida do quadro. A primeira versão limita cada quadro a 64 colunas e 2.000 tarefas. A interface busca um snapshot do quadro quando há atualização.

As evidências e os limites da validação estão em [VALIDATION.md](VALIDATION.md). As escolhas da interface estão em [DESIGN.md](DESIGN.md).
