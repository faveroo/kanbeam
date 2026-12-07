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

## Limites operacionais

O servidor envia versão e presença pelo WebSocket e recupera o snapshot completo quando há mudança. O navegador reaproveita colunas idênticas. O limite é de 2.000 tarefas por quadro. Presença e coordenação imediata foram implementadas para uma instância BEAM. O workflow Linux também concluiu a inicialização do Compose, os testes HTTP com a role de runtime e as verificações do pacote Erlang. [Execução no GitHub Actions](https://github.com/faveroo/kanbeam/actions/runs/47892640767). Os testes automatizados de acessibilidade cobrem os estados e regras indicados acima.
