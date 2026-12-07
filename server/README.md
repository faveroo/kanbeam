# Servidor Kanbeam

A aplicação inicia o pool Pog, os supervisores dos quadros e o servidor Wisp/Mist em `src/kanbeam_server.gleam`. Os componentes da interface ficam em `src/kanbeam/ui/`, com estilos e comportamento de navegador em `public/`.

A partir deste diretório, `gleam test` executa os testes Gleeunit e `gleam run` inicia o serviço. Consulte o [README do projeto](../README.md) para preparar o PostgreSQL, configurar as variáveis de ambiente e executar os testes de integração.
