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
5. Em **Opções → Gerenciar etiquetas**, crie etiquetas com nome, cor e descrição. Abra uma tarefa para adicionar ou remover cada etiqueta. **Filtrar por etiquetas** mostra as tarefas que têm todas as etiquetas selecionadas.
6. **Histórico** mostra as 30 alterações mais recentes. O contador de arquivadas abre uma lista paginada com pesquisa, filtros e restauração. Ao excluir uma coluna, mova ou exclua suas tarefas primeiro, inclusive as arquivadas. Remover um participante também remove suas atribuições no quadro.

Em novos quadros, **Concluído** registra a data de conclusão ao receber uma tarefa. O proprietário pode alterar essa regra nas opções de cada coluna. O arquivamento automático começa em 30 dias e aceita 7, 15, 30, 60 ou 90 dias, além de **Nunca**. O arquivamento manual está no detalhe de uma tarefa ativa. A restauração reinsere a tarefa na coluna de origem e reinicia o prazo automático para uma tarefa que segue concluída. O arquivamento mantém o identificador, as etiquetas, as atribuições e os vínculos com issues. A exclusão remove a tarefa.

### Encontrar e acompanhar o trabalho

- Use **Pesquisar tarefas ou issues** para buscar no título, na descrição ou por referências como `dono/repo#123`. Em **Filtros**, combine responsável, prioridade e etiquetas. Abra o cartão e use **Copiar link** para compartilhar o endereço com participantes do quadro. O mesmo link abre o cartão depois de movê-lo ou arquivá-lo.
- Em **Minhas tarefas**, consulte suas atribuições pendentes de todos os quadros. O prazo é opcional e é exibido conforme a data local do navegador. **Notificações** reúne atribuições feitas por outras pessoas e menções em comentários.
- No cartão, abra **Checklist** para adicionar um item por linha. Salve a lista como modelo para reutilizar seus itens em outras tarefas do mesmo quadro. Use **Comentários → Mencionar participantes** para associar pessoas ao comentário.
- O botão **Mover** no cartão abre a escolha de coluna, início, fim ou posição exata. Se duas edições alterarem o mesmo campo, a interface mostra a versão atual e permite manter o rascunho ou escolher o valor salvo.
- Nas opções da coluna, defina um limite visual de tarefas ativas e após quantos dias sinalizar uma tarefa parada. A contagem considera toda a coluna, inclusive com filtros. O tempo nessa coluna é reiniciado ao mover ou restaurar a tarefa. Para tarefas pendentes que já existiam antes desse recurso, a contagem começa na migração. Informe um motivo no cartão para sinalizar um bloqueio.

## GitHub Issues

O [guia de integração](GITHUB_INTEGRATION.md) detalha a configuração e o roteiro de validação de ponta a ponta.

Cada conta pode conectar seu GitHub App em **Meu perfil → Meu GitHub** e autorizar os **repositórios públicos** da instalação. O proprietário do quadro escolhe os repositórios que deseja sincronizar em **Opções → Integrações**. Participantes do quadro podem ver as issues importadas. Editores podem atualizar no GitHub os campos sincronizados das tarefas vinculadas. A criação explícita de issues, a importação e a administração da integração exigem o proprietário.

### Configurar o App

1. Abra **Meu GitHub** e copie a URL do webhook da conta. Crie um GitHub App com **Issues: Read and write** e mantenha **Metadata: Read-only**. Configure a URL e um secret aleatório exclusivo. Assine os eventos **Issues**, **Label** e **Repository**. [Criar um GitHub App](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app).
2. Instale o App nos repositórios escolhidos e gere uma chave privada. Em **Meu GitHub**, informe o App ID, o Installation ID, o PEM, o secret e o nome `dono/repositório`. O Kanbeam verifica que o App está autorizado a escrever em Issues e guarda as credenciais criptografadas. Use **Autorizar repositório** para adicionar outros repositórios da instalação.
3. Em **Opções → Integrações**, conecte um repositório autorizado, escolha as colunas de entrada, conclusão e reabertura e selecione os campos sincronizados. **Importar issues** importa o acervo existente. **Criar issue no GitHub** fica no detalhe de uma tarefa local. Para trocar de instalação, remova as integrações correspondentes dos quadros e então remova o App em **Meu GitHub**.
4. Em **Triagem de issues**, associe etiquetas do repositório a colunas e escolha se somente issues com regras correspondentes podem entrar. Para examinar o efeito antes de importar, use a prévia das 25 issues mais recentes.

A implantação precisa de `GITHUB_CREDENTIALS_KEY`, uma chave de 32 bytes em hexadecimal. `scripts/local_env.py` já gera a chave para novos ambientes. Guarde-a com o backup do banco, pois ela é necessária para ler as credenciais salvas. A configuração compartilhada por `GITHUB_APP_ID`, `GITHUB_APP_KEY_FILE`, `GITHUB_WEBHOOK_SECRET` e concessões via `scripts/github_access.py` continua disponível para instalações existentes.

### Sincronização e conflitos

- O serviço valida a assinatura no corpo original da entrega e confirma o armazenamento antes de responder `202`. O worker BEAM busca o estado atual da issue e descarta versões remotas anteriores à já observada. O vínculo usa o ID da issue dentro da integração. O número serve para navegação.
- Alterações locais e suas entradas na outbox são gravadas na mesma transação. A interface confirma o salvamento local e apresenta o estado da sincronização separadamente. Na saída, o worker compara os campos habilitados com a última versão remota observada. Se o GitHub tiver mudado desde essa versão e o conteúdo divergir da alteração local, o GitHub prevalece. O REST do GitHub deixa uma janela entre a leitura de comparação e a escrita. A reconciliação periódica cobre mudanças posteriores e entregas perdidas. [Práticas para a API REST](https://docs.github.com/en/rest/using-the-rest-api/best-practices-for-using-the-rest-api).
- A sincronização de etiquetas compara cada inclusão e remoção com a última lista observada. Alterações em etiquetas diferentes se combinam. A confirmação de uma escrita preserva as novas alterações feitas no cartão enquanto a resposta do GitHub estava em trânsito.
- Arquivar ou excluir uma tarefa não fecha nem exclui a issue. A reabertura de uma issue ligada restaura a tarefa existente se a reabertura for posterior ao arquivamento. Excluir localmente deixa um registro de desvinculação para impedir reimportação automática enquanto a integração existir.
- A fila aplica retentativas com espera exponencial e jitter, pausa com os cabeçalhos de rate limit e preserva falhas persistentes. O proprietário pode tentar novamente em **Integrações**. Se a resposta de criação se perder, a fila busca o marcador da solicitação no corpo da issue. Uma busca inconclusiva gera o estado 460 e exige verificação no repositório antes que a operação possa ser resolvida.
- A política de acesso exige repositórios públicos mesmo quando o token de instalação permite acesso privado. A leitura do conteúdo usa a API pública pelo ID do repositório. Se o acesso for revogado ou o repositório se tornar privado, as próximas verificações bloqueiam a integração. Cópias obtidas enquanto o conteúdo era público continuam no quadro. Os tokens de instalação são temporários e limitados a um repositório. A leitura pública tem uma cota compartilhada por IP, o que pode prolongar importações grandes. Títulos e descrições do GitHub são exibidos como texto.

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
| `GITHUB_CREDENTIALS_KEY` | Chave de 32 bytes em hexadecimal. Habilita a configuração de Apps por conta e protege as credenciais no banco. |
| `GITHUB_WEBHOOK_BASE_URL` | Origem HTTPS pública para os webhooks, quando diferente de `APP_ORIGIN`. |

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

Para medir a memória do coordenador, execute `gleam run -m persisted_room_probe` em `server/` com `BENCHMARK_ROOM_MEMORY=1` e acesso a um PostgreSQL descartável. Use o mesmo secret descartável em `GITHUB_WEBHOOK_SECRET` no servidor e no processo de teste para habilitar a verificação HTTP de webhooks.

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

A topologia validada usa **uma instância BEAM**. A sincronização imediata e a presença entre múltiplas réplicas independentes exigem distribuição de eventos entre elas. O histórico e os recibos permanecem no PostgreSQL durante a vida do quadro. Cada quadro pode ter até 64 colunas. O banco mantém tarefas ativas e arquivadas na mesma tabela, com índices parciais e páginas por cursor. O quadro carrega até 20 cartões por coluna, enquanto o arquivo carrega até 25 por página. Uma alteração na versão do quadro invalida o cursor da página ativa.

As evidências e os limites da validação estão em [VALIDATION.md](VALIDATION.md). As escolhas da interface estão em [DESIGN.md](DESIGN.md).
