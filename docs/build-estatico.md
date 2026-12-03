# Build estático (musl + mbedTLS + SQLite)

O binário de distribuição não depende de `libsqlite3`, `libssl` nem da glibc
do alvo. O stack é:

- **Odin** para o agente.
- **mbedTLS 3.6.2** vendorizado em `vendor/mbedtls` (TLS 1.2/1.3, cliente).
- **SQLite 3.45.1** amalgamation em `vendor/sqlite3` (domínio público).
- **musl** para a libc estática.
- **CA bundle** embutido em `vendor/ca/ca-certificates.crt`; atualize-o junto
  com o sistema quando houver rotação de raízes.

## Dependências de desenvolvimento

```sh
./scripts/build-deps.sh          # glibc; gera build/libagnt_tls.a e libsqlite3.a
odin test tests
```

## Binário estático

```sh
./scripts/build-static.sh        # musl; gera build/agnt-static
file build/agnt-static           # ELF ... statically linked
```

O Odin não tem um target `linux_amd64_musl` embutido para executáveis. O script
gera os objetos com `odin build -build-mode:object` e faz o link manual com
`musl-gcc -static`. As bibliotecas C precisam ser compiladas com o mesmo libc;
não use os `.a` do sistema (glibc) no link musl.

## Tamanho medido nesta árvore

| Item | Tamanho |
|---|---:|
| `build/agnt-static` com `strip` | 3,6 MiB |
| Binário glibc com mbedTLS/SQLite vendorizados | 4,2 MiB |
| CA bundle embutida | 167 KiB |

## Limites

- `bwrap` continua sendo um executável externo ao binário. Sem ele, o sandbox
  de `run_shell_command` fica indisponível; use `AGNT_SHELL_SANDBOX=off` ou
  instale `bubblewrap` no alvo.
- O build é Linux x86_64; musl não resolve portabilidade para macOS/Windows.
- A CA embutida é um snapshot. Para um agente de longa duração, prefira um
  bundle atualizável fora do binário ou uma política de rebuild periódico.
