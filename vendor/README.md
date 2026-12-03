# Dependências vendorizadas

- `mbedtls/` — Mbed TLS 3.6.2, Apache-2.0. Fonte oficial:
  https://github.com/Mbed-TLS/mbedtls/releases/tag/mbedtls-3.6.2
- `sqlite3/` — SQLite amalgamation 3.45.1, domínio público.
  https://www.sqlite.org/2024/sqlite-amalgamation-3450100.zip
- `ca/` — bundle de CAs do pacote `ca-certificates` do sistema, embutido no
  binário para que HTTPS não dependa de `/etc/ssl` no alvo. Atualize junto com
  o sistema e recompile.
- `tls/` — ponte C entre o Odin e o mbedTLS; mantém a ABI do mbedTLS fora do
  código Odin.

As bibliotecas compiladas (`build/*.a`) não são versionadas: rode
`./scripts/build-deps.sh` após clonar.
