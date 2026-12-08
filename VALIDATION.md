# Validação do Kanbeam

## Ambiente local

Verificação em 7 de dezembro de 2026 no Windows, com Gleam 1.19.2, Erlang/OTP 29.1.2, PostgreSQL 17.12, pool Pog, servidor Mist e Chromium em loopback. O banco usado era descartável. As senhas e os tokens de teste foram gerados durante a execução.

| Verificação | Evidência |
| --- | --- |
| Base inicial | 139 testes Gleeunit aprovados no commit `d387e61` |
| Domínio, OTP e renderização | 141 testes Gleeunit aprovados; build com warnings-as-errors |
| Persistência | Seis testes PostgreSQL cobrem isolamento, versão, idempotência, ordenação, FK de atribuição e remoção de participante |
| HTTP e WebSocket | Quatro testes exercitam concorrência, recuperação, revogação de sessão, origem, remoção de participante, reconexão e edição entre duas contas com sockets independentes |
| Falha de processo | Após um commit, o teste encerra o coordenador, repete o comando e confirma a versão persistida antes de gravar o próximo comando |
| Navegador | Cadastro, código de recuperação, login, criação de quadro, seis tarefas, movimentação por formulário e drag-and-drop, persistência do tema e reconexão |
| Acessibilidade | axe-core 4.11.0 executado em sete capturas, com regras WCAG 2 A/AA e 2.1 AA. Nenhuma violação retornada nesses estados |
| Revisão visual | Login, quadro vazio, desktop, tablet, celular, detalhe e desconexão. O cabeçalho do quadro e o espaçamento do login foram ajustados e revistos |
| Dependências | Checksums das 29 versões no manifesto conferidos com o Hex. Nenhuma versão retirada nem aviso de segurança listado nessa consulta |
| Empacotamento | `gleam export erlang-shipment` gerou os scripts de entrada e os módulos BEAM. O Windows local exigiu junctions para os diretórios `priv` |

## Desempenho

O script `tests/benchmark.py` cria 1.000 tarefas em três colunas. As medições incluem a requisição HTTP autenticada e a resposta completa. A página HTML também inclui a renderização Lustre no servidor.

| Operação | Amostras | Mediana | p95 |
| --- | ---: | ---: | ---: |
| Leitura do snapshot JSON | 30 | 14,8 ms | 32,0 ms |
| Leitura do quadro em HTML | 20 | 45,5 ms | 65,2 ms |
| Renomeação com persistência e verificação de versão | 30 | 5,3 ms | 11,4 ms |

Uma consulta por coluna com 334 tarefas usou o índice de coluna/posição e levou 0,146 ms de execução no PostgreSQL, com 15 blocos já em cache. Esses resultados caracterizam uma execução sequencial local. Capacidade simultânea, latência de rede de produção e tempos em dispositivos móveis físicos exigem medições no ambiente de implantação.

## Limites operacionais da versão inicial

O servidor envia versão e presença pelo WebSocket e recupera o snapshot completo quando há mudança. O navegador reaproveita colunas idênticas. O limite é de 2.000 tarefas por quadro. Presença e coordenação imediata foram implementadas para uma instância BEAM. O workflow Linux também concluiu a inicialização do Compose, os testes HTTP com a role de runtime e as verificações do pacote Erlang. [Execução no GitHub Actions](https://github.com/faveroo/kanbeam/actions/runs/47892640767). Os testes automatizados de acessibilidade cobrem os estados e regras indicados acima.

## Expansão de 8 de dezembro de 2026

Windows, Intel Core i5-12400 (12 threads), 15,7 GiB de RAM, Gleam 1.19.2, Erlang/OTP 29.1.2, PostgreSQL 17.12 e Chromium 153.0.8010.12. O servidor, o banco e os clientes rodaram na mesma máquina em loopback. As requisições usaram sessões autenticadas e o servidor usou a role de runtime. O benchmark roda `VACUUM ANALYZE` sobre as tarefas sintéticas, mede respostas completas e registra o tamanho do corpo antes de qualquer compressão de transporte.

### Resultados

Tempos em ms, no formato mediana / p95. Foram 25 amostras para o snapshot e 20 para cada outra operação HTTP. Cada linha representa um quadro com três colunas.

| Ativas / arquivadas | Snapshot JSON | Quadro HTML | Página ativa | Página arquivada | Renomeação |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1.000 / 1.000 | 13,3 / 81,5 | 17,1 / 151,9 | 5,7 / 6,3 | 11,2 / 11,8 | 10,6 / 77,0 |
| 4.000 / 6.000 | 13,4 / 35,4 | 17,1 / 41,5 | 6,0 / 6,7 | 31,0 / 32,9 | 16,8 / 603,5 |
| 20.000 / 30.000 | 18,5 / 48,1 | 20,3 / 49,3 | 5,8 / 6,3 | 6,6 / 7,3 | 6,2 / 11,7 |
| 2.000 / 100.000 | 27,2 / 63,8 | 31,6 / 76,0 | 6,0 / 6,7 | 7,0 / 8,1 | 6,2 / 12,2 |

| Ativas / arquivadas | Snapshot / HTML | Chromium (carregamento / heap JS) | Memória do coordenador | 8 escritas concorrentes |
| --- | ---: | ---: | ---: | ---: |
| 1.000 / 1.000 | 21.898 / 48.778 B | 428,8 ms / 1.337 KiB | 3.016 B | 219,4 ms |
| 4.000 / 6.000 | 21.901 / 48.784 B | 210,3 ms / 1.337 KiB | 3.016 B | 119,6 ms |
| 20.000 / 30.000 | 21.902 / 48.786 B | 250,8 ms / 1.337 KiB | 3.016 B | 32,3 ms |
| 2.000 / 100.000 | 21.900 / 48.780 B | 170,8 ms / 1.337 KiB | 3.016 B | 29,4 ms |

O Chromium mediu uma navegação por cenário após a conexão WebSocket. O heap JavaScript é a amostra reportada pelo DevTools após coleta de lixo e cobre o heap JS da página. O coordenador foi observado em uma execução separada com um participante e um comando persistido, após coleta de lixo. Cada cenário mostrou 60 cartões no DOM. Nas escritas concorrentes com a mesma versão, um comando foi confirmado e sete receberam HTTP 409.

No cenário de 100.000 arquivadas, `EXPLAIN (ANALYZE, BUFFERS)` usou `tasks_active_lane` para 21 registros em 0,043 ms e `tasks_archive_history` para 26 registros em 0,082 ms. A função do snapshot completo levou 26,330 ms, com 5.007 blocos encontrados no cache. O snapshot ainda conta registros no PostgreSQL para apresentar os totais exatos. Busca textual seletiva e movimentação que renumera um intervalo grande têm custos diferentes dos percursos medidos. O benchmark local inclui outliers e avalia cenários, sem estabelecer uma capacidade de produção.

### Cobertura da expansão

- Os testes novos verificam etiquetas com normalização Unicode e isolamento, paginação sem duplicações, concorrência com arquivamento, restauração, HMAC sobre o corpo original, deduplicação, importação, eventos antigos, reabertura de arquivadas, mapeamento de responsáveis, atualização de etiquetas, outbox e retentativas. O roteiro do navegador cobre seleção múltipla, filtros do quadro, arquivo, restauração e configurações da integração. O axe-core 4.11.0 aprovou as dez telas capturadas nas regras WCAG 2 A/AA e 2.1 AA selecionadas.
- O probe encerrou um coordenador e confirmou a recuperação da versão persistida e a deduplicação do comando. GitHub App real e chamadas autenticadas de escrita exigem uma instalação e credenciais autorizadas. As instruções estão no README.
- A rodada executou 144 testes Gleam e 21 testes Python, incluindo a retentativa do worker com chave descartável ausente. O transporte Erlang conseguiu ler uma página pública de issues pela API do GitHub. A atualização de um banco na migração 004 com tarefas persistidas passou. O export do pacote Erlang no Windows atual ficou bloqueado pela criação de links simbólicos das dependências.
