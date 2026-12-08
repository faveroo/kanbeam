# Interface do Kanbeam

O quadro ocupa o espaço principal de trabalho. Em telas largas, a barra lateral separa quadros pessoais e compartilhados. No celular, o botão **Quadros** abre essa navegação e a próxima coluna fica parcialmente visível para indicar a rolagem horizontal.

Os títulos usam **Barlow Condensed**. Controles e conteúdo usam **Barlow** nos pesos regular e semibold, com arquivos WOFF2 locais. O verde profundo da navegação, o marcador âmbar do quadro selecionado e as três barras da marca identificam o produto. A preferência de tema fica no navegador.

| Papel | Tema claro | Tema escuro |
| --- | --- | --- |
| Fundo | `#f7f8f5` | `#17231f` |
| Superfície de edição | `#ffffff` | `#263730` |
| Coluna | `#ecefeb` | `#1e2d27` |
| Texto principal | `#203932` | `#e6efe8` |
| Ação primária | `#1e6653` | `#9ed3ba` |

Cartões mostram título, até duas linhas da descrição, prioridade escrita e responsável quando atribuído. A janela de detalhe oferece a descrição integral. O mesmo fluxo permite mover por coluna e posição com teclado. **N** abre uma nova tarefa na primeira coluna e **Esc** fecha a janela. A confirmação de exclusão nomeia o objeto e, no caso do quadro, explica a perda das tarefas e do histórico.

A folha de estilos define cores semânticas, espaçamento, foco, campos e estados dos controles. Os componentes Lustre compartilham os formulários e diálogos. O roteiro de navegador captura o quadro em 1440 × 900, 820 × 1024 e 390 × 844 e verifica estados vazio, preenchido, detalhe e reconexão.

As etiquetas usam texto com contraste de superfície, contorno fino e uma amostra de cor. O seletor permite pesquisar e alternar cada associação com teclado. A barra do quadro reúne o contador de tarefas ativas, acesso ao arquivo e filtros. As colunas exibem uma página de cartões por vez e mantêm os controles de movimentação por posição. As tarefas vinculadas mostram a marca do GitHub e o número da issue. O detalhe oferece o link original e o estado da sincronização.
